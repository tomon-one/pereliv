//! Проигрыватель: микшер в потоке звука карты и команды к нему.
//! Методы зовутся из потока окна и не ждут карту: выход открывает и держит свой поток (`Keeper`).
//! При обработке звуковых данных поток не ждёт и не выделяет память.

use crate::i18n::{self, tr};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{SampleFormat, StreamConfig};
use rtrb::{Consumer, Producer, RingBuffer};

use crate::decode::ReadError;
use crate::feed::{Feed, MAX_BLEND_SECONDS, Played};
use crate::loudness::db_to_amplitude;
use crate::mix::{BLOCK, Deck, Event, Mixer};

pub const HUSH: Duration = Duration::from_millis(200);

/// Перемотка: переход внутри трека, только чтобы не щёлкнуло.
const SEEK_FADE: Duration = Duration::from_millis(15);

const READY: Duration = Duration::from_millis(300);

const STALL: Duration = Duration::from_millis(1500);

/// Чаще этого выход не переоткрывается: устройство может пропасть надолго.
const RETRY: Duration = Duration::from_secs(1);

/// Столько на паузе после последней команды — и выход останавливается; новая команда будит.
const SLEEP_AFTER: Duration = Duration::from_secs(2);

/// Так часто поток выхода смотрит, жива ли карта; команда будит его сразу.
const TICK: Duration = Duration::from_millis(200);

/// Столько запуск ждёт первого выхода. Звуковой сервер завис — окно открывается без звука, выход догонит.
const START_WAIT: Duration = Duration::from_secs(2);

/// Частота до первого выхода; у карты другая — микшер новый.
const FIRST_RATE: u32 = 48_000;

enum Command {
    Switch(Deck, u64),
    Next(Option<Deck>),
    Blend(u64),
    Direct(bool),
    Volume(f32),
    Paused(bool),
    Gain(u64, f32),
    Stop,
}

#[derive(Default)]
struct Now {
    id: AtomicU64,
    frame: AtomicU64,
    calls: AtomicU64,
    /// До какого вызова выхода считать его неисправным. MAX — требуется переоткрытие.
    recover_at: AtomicU64,
    /// Пик басов, `f32` битами: у неотрицательных порядок битов — порядок чисел, `fetch_max` честен.
    level: AtomicU32,
}

/// Фильтр басов в один шаг: срез ~150 Гц — бочка и бас, без тарелок и голоса.
const LOW: f32 = 0.02;

const NONE: u64 = u64::MAX;

#[derive(Debug)]
pub enum PlayerError {
    NoDevice,
    Device(String),
    Read(ReadError),
}

impl std::fmt::Display for PlayerError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            PlayerError::NoDevice => f.write_str(tr("нет устройства вывода звука")),
            PlayerError::Device(e) => write!(f, "{}: {e}", tr("устройство звука")),
            PlayerError::Read(e) => write!(f, "{e}"),
        }
    }
}

/// Что окно велит потоку выхода. Блокировка — на миг: карту поток выхода открывает без неё.
struct Wish {
    paused: bool,
    volume: f32,
    blend_seconds: f64,
    direct: bool,
    last_command: Instant,
    /// Была команда: спящий выход проснуться.
    woken: bool,
    /// Переоткрыть выход сразу, не ждать [RETRY].
    retry_now: bool,
    forced_rate: Option<u32>,
    quit: bool,
}

/// Общее у окна и потока выхода.
struct Out {
    wish: Mutex<Wish>,
    nudge: Condvar,
    rate: AtomicU32,
    #[cfg(target_os = "android")]
    output: AtomicU32,
    /// Окно отдало микшеру трек: смена частоты его сбросит — нужен `Reset`.
    dealt: AtomicBool,
    /// Сказано ли уже «выхода нет»: событие — по смене, не раз в секунду.
    silent: AtomicBool,
    /// С какого мига поток выхода открывает карту: висит дольше [START_WAIT] — выхода нет.
    opening: Mutex<Option<Instant>>,
    told: Mutex<Vec<Event>>,
}

impl Out {
    fn tell(&self, event: Event) {
        lock(&self.told).push(event);
    }

    /// Выхода нет — экран и журнал узнают, а не только stderr раз в секунду.
    fn say_silent(&self) {
        if !self.silent.swap(true, Ordering::SeqCst) {
            self.tell(Event::NoOutput);
        }
    }
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

pub struct Player {
    /// Переезжают в новый поток при переоткрытии выхода; поток звука берёт их без ожидания (`try_lock`).
    audio: Arc<Mutex<Audio>>,
    out: Arc<Out>,
    commands: Producer<Command>,
    events: Consumer<Event>,
    retired: Consumer<Deck>,
    now: Arc<Now>,
    next_id: u64,
    played: Option<Played>,
}

impl Player {
    pub fn new() -> Result<Player, PlayerError> {
        let (commands, command_rx) = RingBuffer::<Command>::new(64);
        let (event_tx, events) = RingBuffer::<Event>::new(256);
        let (retired_tx, retired) = RingBuffer::<Deck>::new(16);
        let now = Arc::new(Now { id: AtomicU64::new(NONE), ..Now::default() });
        let audio = Arc::new(Mutex::new(Audio {
            mixer: Mixer::new(FIRST_RATE),
            mixed: vec![0.0; BLOCK * 2],
            low: 0.0,
            commands: command_rx,
            events: event_tx,
            retired: retired_tx,
            now: now.clone(),
        }));
        let out = Arc::new(Out {
            wish: Mutex::new(Wish {
                paused: false,
                volume: 1.0,
                blend_seconds: 0.0,
                direct: false,
                last_command: Instant::now(),
                woken: false,
                retry_now: false,
                forced_rate: None,
                quit: false,
            }),
            nudge: Condvar::new(),
            rate: AtomicU32::new(FIRST_RATE),
            #[cfg(target_os = "android")]
            output: AtomicU32::new(0),
            dealt: AtomicBool::new(false),
            silent: AtomicBool::new(false),
            opening: Mutex::new(Some(Instant::now())),
            told: Mutex::new(Vec::new()),
        });
        let (first_tx, first) = mpsc::channel();
        let keeper = Keeper {
            out: out.clone(),
            audio: audio.clone(),
            now: now.clone(),
            stream: None,
            asleep: false,
            pause_unsupported: false,
            last_calls: (0, Instant::now()),
            last_try: None,
            first: Some(first_tx),
        };
        std::thread::Builder::new()
            .name("pereliv-output".into())
            .spawn(move || keeper.run())
            .map_err(|e| PlayerError::Device(e.to_string()))?;
        // Ошибка — `player` уходит, его `Drop` останавливает поток выхода
        let player = Player { audio, out, commands, events, retired, now, next_id: 0, played: None };
        match first.recv_timeout(START_WAIT) {
            Ok(Err(e)) => return Err(e),
            Ok(Ok(())) => {}
            Err(reason) => {
                // Между тайм-аутом и этой проверкой выход мог уже открыться.
                let opening = lock(&player.out.opening);
                if opening.is_some() || reason == mpsc::RecvTimeoutError::Disconnected {
                    eprintln!("{}", i18n::device_timeout(START_WAIT.as_secs()));
                    player.out.say_silent();
                }
            }
        }
        Ok(player)
    }

    pub fn rate(&self) -> u32 {
        self.out.rate.load(Ordering::SeqCst)
    }

    /// Забрать счётчик сразу после успешного play, seek или set_next.
    pub fn take_played(&mut self) -> Option<Played> {
        self.played.take()
    }

    fn deck(&mut self, path: &Path, gain_db: f64, seconds: f64, standby: bool) -> Result<Deck, PlayerError> {
        // Сперва метка, потом частота: сменивший частоту поток выхода увидит метку и скажет `Reset`
        self.out.dealt.store(true, Ordering::SeqCst);
        let rate = self.rate();
        let feed = Feed::open_buffered(path, rate, seconds, standby).map_err(PlayerError::Read)?;
        let started = Instant::now();
        while !feed.ready((READY.as_secs_f64() * rate as f64) as usize) && started.elapsed() < READY * 3 {
            std::thread::sleep(Duration::from_millis(2));
        }
        let id = self.next_id;
        self.next_id += 1;
        self.played = Some(feed.played(rate));
        Ok(Deck {
            id,
            source: Box::new(feed),
            gain: db_to_amplitude(gain_db),
            target: None,
            start: (seconds * rate as f64).round() as u64,
            played: 0,
        })
    }

    pub fn play(&mut self, path: &Path, gain_db: f64) -> Result<u64, PlayerError> {
        self.switch(path, gain_db, 0.0, HUSH)
    }

    pub fn set_next(&mut self, next: Option<(&Path, f64)>) -> Result<Option<u64>, PlayerError> {
        let deck = next.map(|(path, gain_db)| self.deck(path, gain_db, 0.0, true)).transpose()?;
        let id = deck.as_ref().map(|d| d.id);
        self.send(Command::Next(deck));
        Ok(id)
    }

    pub fn seek(&mut self, path: &Path, gain_db: f64, seconds: f64) -> Result<u64, PlayerError> {
        self.switch(path, gain_db, seconds, SEEK_FADE)
    }

    fn switch(&mut self, path: &Path, gain_db: f64, seconds: f64, fade: Duration) -> Result<u64, PlayerError> {
        let deck = self.deck(path, gain_db, seconds, false)?;
        let id = deck.id;
        self.send(Command::Switch(deck, (fade.as_secs_f64() * self.rate() as f64) as u64));
        Ok(id)
    }

    pub fn set_blend(&mut self, seconds: f64) {
        let seconds = seconds.clamp(0.0, MAX_BLEND_SECONDS as f64);
        lock(&self.out.wish).blend_seconds = seconds;
        self.send(Command::Blend((seconds * self.rate() as f64) as u64));
    }

    pub fn set_direct(&mut self, direct: bool) {
        lock(&self.out.wish).direct = direct;
        self.send(Command::Direct(direct));
    }

    pub fn set_volume(&mut self, volume: f32) {
        lock(&self.out.wish).volume = volume;
        self.send(Command::Volume(volume));
    }

    pub fn set_paused(&mut self, paused: bool) {
        lock(&self.out.wish).paused = paused;
        self.send(Command::Paused(paused));
    }

    /// Замер пришёл, когда трек уже стоял.
    pub fn set_gain(&mut self, id: u64, gain_db: f64) {
        self.send(Command::Gain(id, db_to_amplitude(gain_db)));
    }

    pub fn stop(&mut self) {
        self.send(Command::Stop);
    }

    pub fn now(&self) -> Option<(u64, f64)> {
        let id = self.now.id.load(Ordering::Relaxed);
        let frame = self.now.frame.load(Ordering::Relaxed);
        (id != NONE).then(|| (id, frame as f64 / self.rate() as f64))
    }

    pub fn level(&self) -> f32 {
        f32::from_bits(self.now.level.swap(0, Ordering::Relaxed))
    }

    // Android назначает ID на время подключения. Ноль оставляет маршрут системе.
    #[cfg(target_os = "android")]
    pub fn select_output(&mut self, id: u32) {
        if self.out.output.swap(id, Ordering::SeqCst) != id {
            self.break_output(false);
        }
    }

    #[cfg(target_os = "android")]
    pub fn output(&self) -> u32 {
        self.out.output.load(Ordering::SeqCst)
    }

    pub fn break_output(&mut self, new_rate: bool) {
        self.now.recover_at.store(u64::MAX, Ordering::Relaxed);
        let mut wish = lock(&self.out.wish);
        wish.retry_now = true;
        if new_rate {
            wish.forced_rate = Some(if self.rate() == 48_000 { 44_100 } else { 48_000 });
        }
        drop(wish);
        self.out.nudge.notify_one();
    }

    pub fn poll(&mut self) -> Vec<Event> {
        self.free_retired();
        // Ошибки нет, открытие просто стоит (ушёл менеджер сервера): человеку — то же «выхода нет»
        // Под той же блокировкой, что и «вернулся»: иначе «нет» могло бы прийти после него и остаться
        let opening = lock(&self.out.opening);
        if opening.is_some_and(|t| t.elapsed() > START_WAIT) {
            self.out.say_silent();
        }
        drop(opening);
        let mut events = std::mem::take(&mut *lock(&self.out.told));
        while let Ok(event) = self.events.pop() {
            events.push(event);
        }
        events
    }

    fn send(&mut self, command: Command) {
        {
            let mut wish = lock(&self.out.wish);
            wish.last_command = Instant::now();
            wish.woken = true;
        }
        self.out.nudge.notify_one();
        // Очередь на 64 команды переполняется, только если поток звука стоит (выхода нет):
        // тогда команды применяются к микшеру здесь, иначе лишние терялись — громкость, «следующий»
        if let Err(rtrb::PushError::Full(command)) = self.commands.push(command) {
            let mut audio = lock(&self.audio);
            audio.apply_commands();
            audio.apply(command);
        }
        self.free_retired();
    }

    fn free_retired(&mut self) {
        while let Ok(deck) = self.retired.pop() {
            if let Some(trouble) = deck.source.trouble() {
                eprintln!("{} {}: {trouble}", tr("звук: трек"), deck.id);
            }
        }
    }
}

impl Drop for Player {
    /// Поток выхода не ждать: он может стоять в зависшем сервере. Выйдет сам и закроет выход.
    fn drop(&mut self) {
        lock(&self.out.wish).quit = true;
        self.out.nudge.notify_one();
    }
}

/// Поток выхода: открывает карту, следит, что она жива, усыпляет на паузе.
/// Открытие может стоять сколько угодно (ушёл менеджер звукового сервера) — окно при этом не ждёт.
struct Keeper {
    out: Arc<Out>,
    audio: Arc<Mutex<Audio>>,
    now: Arc<Now>,
    stream: Option<cpal::Stream>,
    asleep: bool,
    pause_unsupported: bool,
    last_calls: (u64, Instant),
    last_try: Option<Instant>,
    /// Пока ждёт запуск: ему — итог первой попытки.
    first: Option<mpsc::Sender<Result<(), PlayerError>>>,
}

impl Keeper {
    fn run(mut self) {
        loop {
            let (paused, idle, woken, retry_now) = {
                let mut wish = lock(&self.out.wish);
                if self.first.is_none() && !(wish.quit || wish.woken || wish.retry_now) {
                    // Спящему выходу делать нечего до команды
                    let tick = if self.asleep { Duration::from_secs(60) } else { TICK };
                    wish = self.out.nudge.wait_timeout(wish, tick).unwrap_or_else(|e| e.into_inner()).0;
                }
                if wish.quit {
                    return;
                }
                let woken = std::mem::take(&mut wish.woken);
                let retry_now = std::mem::take(&mut wish.retry_now);
                (wish.paused, wish.last_command.elapsed(), woken, retry_now)
            };
            self.keep(paused, idle, woken, retry_now);
        }
    }

    /// Карта пропала — открыть выход заново: та же частота играет дальше, другая сбрасывает треки (`Reset`).
    fn keep(&mut self, paused: bool, idle: Duration, woken: bool, retry_now: bool) {
        if self.audio.is_poisoned() {
            // Паника в потоке звука: микшер новый, играющий окно начнёт заново
            eprintln!("{}", tr("звук: сбой в потоке звука, треки начаты заново"));
            self.renew_mixer(self.out.rate.load(Ordering::SeqCst));
            self.audio.clear_poison();
        }
        #[cfg(target_os = "android")]
        let idle = if retry_now {
            self.asleep = false;
            Duration::ZERO
        } else {
            idle
        };
        if woken && self.asleep {
            self.asleep = false;
            // Не считать сон зависанием карты
            self.last_calls = (self.now.calls.load(Ordering::Relaxed), Instant::now());
            if let Some(stream) = &self.stream {
                let _ = stream.play();
            }
        }
        if paused && !self.asleep && !self.pause_unsupported && idle > SLEEP_AFTER
            && let Some(stream) = &self.stream {
            match stream.pause() {
                Ok(()) => self.asleep = true,
                Err(e) => self.pause_unsupported = e.kind() == cpal::ErrorKind::UnsupportedOperation,
            }
        }
        if self.asleep {
            return;
        }
        let calls = self.now.calls.load(Ordering::Relaxed);
        if calls != self.last_calls.0 {
            self.last_calls = (calls, Instant::now());
        }
        let stalled = self.last_calls.1.elapsed() > STALL;
        let failed = calls < self.now.recover_at.load(Ordering::Relaxed);
        let due = retry_now || self.last_try.is_none_or(|t| t.elapsed() >= RETRY);
        if !(stalled || failed || self.stream.is_none()) || !due {
            return;
        }
        *lock(&self.out.opening) = Some(Instant::now());
        let result = self.reopen();
        *lock(&self.out.opening) = None;
        if let Err(e) = &result {
            if !matches!(e, PlayerError::NoDevice) {
                eprintln!("{}: {e}", tr("звук"));
            }
            self.out.say_silent();
        }
        if let Some(first) = self.first.take() {
            // Запуск уже не ждёт — итог только в событиях
            let _ = first.send(result);
        }
    }

    fn reopen(&mut self) -> Result<(), PlayerError> {
        self.last_try = Some(Instant::now());
        self.stream = None;
        self.pause_unsupported = false;
        self.now.recover_at.store(0, Ordering::Relaxed);
        let device = cpal::default_host().default_output_device().ok_or(PlayerError::NoDevice)?;
        let default = device.default_output_config().map_err(|e| PlayerError::Device(e.to_string()))?;
        // Прежняя частота, если устройство её берёт: треки не прерываются. Первый выход — частота карты
        let forced = lock(&self.out.wish).forced_rate.take();
        let rate = self.out.rate.load(Ordering::SeqCst);
        let wanted = forced.or(self.first.is_none().then_some(rate));
        let same = wanted.and_then(|wanted| {
            device.supported_output_configs().ok().and_then(|mut all| {
                all.find(|c| c.sample_format() == default.sample_format() && c.channels() == default.channels())
                    .and_then(|c| c.try_with_sample_rate(wanted))
            })
        });
        let config = same.unwrap_or(default);
        let new_rate = config.config().sample_rate;
        if new_rate != rate {
            self.renew_mixer(new_rate);
        }
        #[cfg(target_os = "android")]
        let selected = {
            let id = self.out.output.load(Ordering::SeqCst);
            if id == 0 {
                None
            } else {
                // Частоту микшера сохраняем. AAudio сам согласует её с новым выходом.
                let key = cpal::DeviceId::new(cpal::HostId::AAudio, id.to_string());
                let result = cpal::default_host().device_by_id(&key)
                    .ok_or(PlayerError::NoDevice)
                    .and_then(|d| open_stream(&d, config.clone(), &self.audio, &self.now));
                match result {
                    Ok(stream) => Some(stream),
                    Err(error) => {
                        eprintln!("{}: {error}", tr("звук"));
                        let _ = self.out.output.compare_exchange(id, 0, Ordering::SeqCst, Ordering::SeqCst);
                        None
                    }
                }
            }
        };
        #[cfg(not(target_os = "android"))]
        let selected = None;
        self.stream = Some(match selected {
            Some(stream) => stream,
            None => open_stream(&device, config, &self.audio, &self.now)?,
        });
        self.last_calls = (self.now.calls.load(Ordering::Relaxed), Instant::now());
        let mut opening = lock(&self.out.opening);
        *opening = None;
        let was_silent = self.out.silent.swap(false, Ordering::SeqCst);
        drop(opening);
        if was_silent {
            self.out.tell(Event::OutputBack);
        }
        if was_silent || self.first.is_none() {
            eprintln!("{}", i18n::device_reopened(new_rate));
        }
        Ok(())
    }

    fn renew_mixer(&mut self, rate: u32) {
        let (blend_seconds, volume, paused, direct) = {
            let wish = lock(&self.out.wish);
            (wish.blend_seconds, wish.volume, wish.paused, wish.direct)
        };
        let mut audio = lock(&self.audio);
        // Прежние треки освобождаются здесь, не в потоке звука
        audio.mixer = Mixer::new(rate);
        audio.mixer.set_blend((blend_seconds * rate as f64) as u64);
        audio.mixer.set_volume(volume);
        audio.mixer.set_paused(paused);
        audio.mixer.set_direct(direct);
        drop(audio);
        self.out.rate.store(rate, Ordering::SeqCst);
        // Трек с прежней частотой мог уйти в очередь команд и после — его тоже сменит `Reset`
        if self.out.dealt.load(Ordering::SeqCst) {
            self.out.tell(Event::Reset);
        }
    }
}

struct Audio {
    mixer: Mixer,
    mixed: Vec<f32>,
    low: f32,
    commands: Consumer<Command>,
    events: Producer<Event>,
    retired: Producer<Deck>,
    now: Arc<Now>,
}

impl Audio {
    fn apply(&mut self, command: Command) {
        match command {
            Command::Switch(deck, fade) => self.mixer.switch_queued(deck, fade),
            Command::Next(deck) => self.mixer.set_next(deck),
            Command::Direct(direct) => self.mixer.set_direct(direct),
            Command::Blend(frames) => self.mixer.set_blend(frames),
            Command::Volume(v) => self.mixer.set_volume(v),
            Command::Paused(p) => self.mixer.set_paused(p),
            Command::Gain(id, gain) => self.mixer.set_gain(id, gain),
            Command::Stop => self.mixer.stop(),
        }
    }

    fn apply_commands(&mut self) {
        while let Ok(command) = self.commands.pop() {
            self.apply(command);
        }
    }

    fn step(&mut self, frames: usize) -> &[f32] {
        self.apply_commands();
        let silent = self.mixer.is_silent();
        self.mixer.render_output(&mut self.mixed[..frames * 2]);
        if !silent || self.low != 0.0 {
            let mut top = 0.0f32;
            for [left, right] in self.mixed[..frames * 2].as_chunks::<2>().0 {
                self.low += LOW * ((left + right) * 0.5 - self.low);
                top = top.max(self.low.abs());
            }
            // Остаток фильтра индикатора после затухания может застрять на субнормальном числе.
            if self.low.abs() < 1e-20 { self.low = 0.0; }
            self.now.level.fetch_max(top.to_bits(), Ordering::Relaxed);
        }
        for event in self.mixer.events.drain(..) {
            let _ = self.events.push(event);
        }
        for deck in self.mixer.retired.drain(..) {
            // Очередь полна — трек освободится здесь; редкость, не беда
            let _ = self.retired.push(deck);
        }
        let (id, frame) = self.mixer.now().unwrap_or((NONE, 0));
        self.now.id.store(id, Ordering::Relaxed);
        self.now.frame.store(frame, Ordering::Relaxed);
        &self.mixed[..frames * 2]
    }
}

impl Now {
    /// Возвращает true для первого сообщения о сбое или при переходе к постоянной ошибке.
    fn output_failed(&self, kind: cpal::ErrorKind) -> bool {
        let calls = self.calls.load(Ordering::Relaxed);
        // ALSA pulse иногда ещё не знает задержку. CPAL повторяет опрос сам.
        // Два запроса данных без новой ошибки дают потоку пройти цикл записи.
        let until = if cfg!(target_os = "linux") && kind == cpal::ErrorKind::BackendError {
            calls.saturating_add(2)
        } else {
            u64::MAX
        };
        let previous = self.recover_at.fetch_max(until, Ordering::Relaxed);
        previous <= calls || (until == u64::MAX && previous != u64::MAX)
    }
}

fn open_stream(
    device: &cpal::Device,
    config: cpal::SupportedStreamConfig,
    audio: &Arc<Mutex<Audio>>,
    now: &Arc<Now>,
) -> Result<cpal::Stream, PlayerError> {
    let format = config.sample_format();
    let config: StreamConfig = config.config();
    let channels = config.channels as usize;
    let broken = now.clone();
    let on_error = move |e: cpal::Error| {
        // Перенаправление на новое устройство, задержка, пропуск — звук идёт дальше
        use cpal::ErrorKind;
        let kind = e.kind();
        if matches!(kind, ErrorKind::DeviceChanged | ErrorKind::RealtimeDenied | ErrorKind::Xrun) {
            return;
        }
        if broken.output_failed(kind) {
            eprintln!("{}: {e}", tr("звук"));
        } else if cfg!(target_os = "linux") && kind == ErrorKind::BackendError {
            // До появления данных о задержке ALSA может будить CPAL без перерыва.
            std::thread::sleep(Duration::from_micros(500));
        }
    };
    fn play<T: cpal::SizedSample + 'static>(
        audio: &Arc<Mutex<Audio>>,
        now: &Arc<Now>,
        channels: usize,
        convert: impl Fn(f32) -> T + Copy + Send + 'static,
    ) -> impl FnMut(&mut [T], &cpal::OutputCallbackInfo) + Send + 'static {
        let audio = audio.clone();
        let now = now.clone();
        move |out, _| fill_card(out, channels, &audio, &now, convert)
    }
    let stream = match format {
        SampleFormat::F32 => {
            device.build_output_stream::<f32, _, _>(config, play(audio, now, channels, |v| v), on_error, None)
        }
        SampleFormat::I16 => {
            device.build_output_stream::<i16, _, _>(config, play(audio, now, channels, to_i16), on_error, None)
        }
        // Карты, что берут только 32 бита целыми (S32)
        SampleFormat::I32 => {
            device.build_output_stream::<i32, _, _>(config, play(audio, now, channels, to_i32), on_error, None)
        }
        other => return Err(PlayerError::Device(i18n::device_format(other))),
    }
    .map_err(|e| PlayerError::Device(e.to_string()))?;
    stream.play().map_err(|e| PlayerError::Device(e.to_string()))?;
    Ok(stream)
}

/// Округление, а не усечение к нулю, и шкала 32768: 16-битный источник при единичном усилении выходит без изменений.
fn to_i16(v: f32) -> i16 {
    (v * 32768.0).round().clamp(i16::MIN as f32, i16::MAX as f32) as i16
}

fn to_i32(v: f32) -> i32 {
    (v as f64 * 2_147_483_648.0).round().clamp(i32::MIN as f64, i32::MAX as f64) as i32
}

fn fill_card<T: Copy>(out: &mut [T], channels: usize, audio: &Mutex<Audio>, now: &Now, convert: impl Fn(f32) -> T + Copy) {
    now.calls.fetch_add(1, Ordering::Relaxed);
    // Паника в микшере — тишина, а не падение; `Player` начнёт заново
    let played = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| match audio.try_lock() {
        Ok(mut audio) => {
            write_out(out, channels, &mut audio, convert);
            true
        }
        // Выход переоткрывается (или микшер сломан): эту долю — тишиной
        Err(_) => false,
    }));
    if !matches!(played, Ok(true)) {
        out.fill(convert(0.0));
    }
}

fn write_out<T: Copy>(
    out: &mut [T],
    channels: usize,
    audio: &mut Audio,
    convert: impl Fn(f32) -> T,
) {
    for chunk in out.chunks_mut(BLOCK * channels) {
        let frames = chunk.len() / channels;
        let mixed = audio.step(frames);
        if channels == 2 {
            for (dst, &sample) in chunk.iter_mut().zip(mixed) {
                *dst = convert(sample);
            }
            continue;
        }
        for (frame, pair) in chunk.chunks_mut(channels).zip(mixed.chunks_exact(2)) {
            if channels == 1 {
                frame[0] = convert((pair[0] + pair[1]) * 0.5);
            } else {
                frame[0] = convert(pair[0]);
                frame[1] = convert(pair[1]);
                for extra in &mut frame[2..] {
                    *extra = convert(0.0);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mix::Source;

    struct Faulty;

    impl Source for Faulty {
        fn fill(&mut self, _: &mut [f32]) -> usize {
            panic!("нарочно");
        }

        fn remaining(&self) -> Option<u64> {
            None
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn backend_recovers_only_after_two_callbacks_without_another_error() {
        use cpal::ErrorKind::{BackendError, DeviceNotAvailable};
        let now = Now::default();
        let failed = || now.calls.load(Ordering::Relaxed) < now.recover_at.load(Ordering::Relaxed);
        assert!(now.output_failed(BackendError));
        assert!(!now.output_failed(BackendError));
        now.calls.store(1, Ordering::Relaxed);
        assert!(failed());
        assert!(!now.output_failed(BackendError));
        now.calls.store(2, Ordering::Relaxed);
        assert!(failed());
        now.calls.store(3, Ordering::Relaxed);
        assert!(!failed());
        assert!(now.output_failed(BackendError));
        assert!(now.output_failed(DeviceNotAvailable));
        now.calls.store(6, Ordering::Relaxed);
        assert!(!now.output_failed(BackendError));
        assert!(failed());
    }

    #[test]
    fn whole_samples_come_out_unchanged() {
        for s in [i16::MIN, -12345, -1, 0, 1, 12345, i16::MAX] {
            assert_eq!(to_i16(s as f32 / 32768.0), s);
            assert_eq!(to_i32(s as f32 / 32768.0), (s as i32) << 16);
        }
        for s in [-8_388_608, -1_234_567, -1, 0, 1, 1_234_567, 8_388_607] {
            assert_eq!(to_i32(s as f32 / 8_388_608.0), s << 8);
        }
        assert_eq!(to_i16(2.0), i16::MAX);
        assert_eq!(to_i16(-2.0), i16::MIN);
        assert_eq!(to_i32(1.0), i32::MAX);
    }

    #[test]
    fn panic_in_the_mixer_gives_silence_not_a_crash() {
        let (_commands, command_rx) = RingBuffer::<Command>::new(4);
        let (event_tx, _events) = RingBuffer::<Event>::new(4);
        let (retired_tx, _retired) = RingBuffer::<Deck>::new(4);
        let now = Arc::new(Now { id: AtomicU64::new(NONE), ..Now::default() });
        let mut mixer = Mixer::new(1000);
        mixer.switch(Deck { id: 1, source: Box::new(Faulty), gain: 1.0, target: None, start: 0, played: 0 }, 0);
        let audio = Mutex::new(Audio {
            mixer,
            mixed: vec![0.0; BLOCK * 2],
            low: 0.0,
            commands: command_rx,
            events: event_tx,
            retired: retired_tx,
            now: now.clone(),
        });
        let mut out = vec![1.0f32; 64];
        fill_card(&mut out, 2, &audio, &now, |v| v);
        assert!(out.iter().all(|&v| v == 0.0));
        // Сломанный микшер заметен снаружи — `Player` заменит его
        assert!(audio.is_poisoned());
        out.fill(1.0);
        fill_card(&mut out, 2, &audio, &now, |v| v);
        assert!(out.iter().all(|&v| v == 0.0));
        assert_eq!(now.calls.load(Ordering::Relaxed), 2);
    }
}
