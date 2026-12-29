//! Сведение: два трека в один поток.
//! Без карты, файлов и потоков, чтобы проверять арифметику тестами; в `render` нет выделения памяти и блокировок.

pub trait Source: Send {
    /// Меньше запрошенного — трек кончился.
    fn fill(&mut self, out: &mut [f32]) -> usize;

    /// При переливе только входящий трек учитывается в статистике.
    fn fill_current(&mut self, out: &mut [f32]) -> usize {
        self.fill(out)
    }

    /// Пока точно неизвестно, сведение не начинается: трек перейдёт в следующий встык.
    fn remaining(&self) -> Option<u64>;

    /// Заполнить весь запас следующего трека в потоке чтения.
    fn prefetch(&self) {}

    fn trouble(&self) -> Option<String> {
        None
    }
}

pub struct Deck {
    pub id: u64,
    pub source: Box<dyn Source>,
    pub gain: f32,
    pub target: Option<f32>,
    pub start: u64,
    pub played: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Event {
    Started(u64),
    Ended(u64),
    Drained,
    /// Треки сброшены: играющий надо начать снова с того же места.
    Reset,
    /// Выхода звука нет (сервер ушёл, карта пропала): играет «в пустоту», позиция стоит.
    NoOutput,
    /// Выход снова есть.
    OutputBack,
}

/// Кривая равномощная: при линейной в середине стыка провал — сигналы складываются мощностями.
pub fn fade_in(t: f32) -> f32 {
    (t.clamp(0.0, 1.0) * std::f32::consts::FRAC_PI_2).sin()
}

pub fn fade_out(t: f32) -> f32 {
    (t.clamp(0.0, 1.0) * std::f32::consts::FRAC_PI_2).cos()
}

pub const BLOCK: usize = 1024;

struct Fade {
    pos: u64,
    len: u64,
}

pub struct Mixer {
    current: Option<Deck>,
    leaving: Option<Deck>,
    next: Option<Deck>,
    fade: Option<Fade>,
    blend: u64,
    volume: f32,
    volume_target: f32,
    /// Шаг громкости за кадр: от тишины до полной за ~20 мс, без щелчка.
    volume_step: f32,
    /// Линейный коэффициент усиления меняется на единицу за секунду.
    gain_step: f32,
    output_gain: f32,
    /// Вход с тишины: 60 мс — холодная смена частоты даёт переходный процесс,
    /// 10 мс его только приглушали.
    enter: u64,
    direct: bool,
    paused: bool,
    scratch_leaving: Vec<f32>,
    /// Убранные треки: освобождать их здесь нельзя (поток звука), их забирают.
    pub retired: Vec<Deck>,
    pub events: Vec<Event>,
}

impl Mixer {
    pub fn new(rate: u32) -> Mixer {
        Mixer {
            current: None,
            leaving: None,
            next: None,
            fade: None,
            blend: 0,
            volume: 1.0,
            volume_target: 1.0,
            volume_step: 1.0 / (rate as f32 * 0.02),
            gain_step: 1.0 / rate as f32,
            output_gain: 1.0,
            enter: (rate as f64 * 0.060).round() as u64,
            direct: false,
            paused: false,
            scratch_leaving: vec![0.0; BLOCK * 2],
            retired: Vec::with_capacity(8),
            events: Vec::with_capacity(16),
        }
    }

    /// Из нескольких команд до запроса карты должна прозвучать только последняя.
    pub(crate) fn switch_queued(&mut self, deck: Deck, fade: u64) {
        if !self.direct && fade > 0 && !self.is_silent()
            && let Some(pending) = self.current.as_mut().filter(|d| d.played == 0)
        {
            self.events.push(Event::Started(deck.id));
            self.retired.push(std::mem::replace(pending, deck));
            if self.leaving.is_some() {
                self.fade = Some(Fade { pos: 0, len: fade });
            }
        } else {
            self.switch(deck, fade);
        }
    }

    /// Трек «следующим» не трогается.
    pub fn switch(&mut self, deck: Deck, fade: u64) {
        if let Some(old) = self.leaving.take() {
            self.retired.push(old);
        }
        self.events.push(Event::Started(deck.id));
        self.fade = None;
        match self.current.replace(deck) {
            Some(old) if !self.direct && fade > 0 && !self.is_silent() => {
                self.leaving = Some(old);
                self.fade = Some(Fade { pos: 0, len: fade });
            }
            Some(old) => self.retired.push(old),
            // С тишины — короткий вход: трек, начавшийся не с нуля, без него щёлкал
            None => self.enter_from_silence(),
        }
    }

    fn enter_from_silence(&mut self) {
        if !self.direct && self.enter > 0 && self.leaving.is_none() {
            self.fade = Some(Fade { pos: 0, len: self.enter });
        }
    }

    pub fn set_next(&mut self, deck: Option<Deck>) {
        if let Some(old) = std::mem::replace(&mut self.next, deck) {
            self.retired.push(old);
        }
    }

    pub fn stop(&mut self) {
        for deck in [self.current.take(), self.leaving.take(), self.next.take()].into_iter().flatten() {
            self.retired.push(deck);
        }
        self.fade = None;
        self.output_gain = 1.0;
    }

    pub fn set_blend(&mut self, frames: u64) {
        self.blend = frames;
    }

    pub fn set_direct(&mut self, direct: bool) {
        self.direct = direct;
        self.output_gain = 1.0;
        if direct {
            self.set_paused(self.paused);
            self.fade = None;
            if let Some(old) = self.leaving.take() {
                self.retired.push(old);
            }
        }
    }

    pub fn set_volume(&mut self, volume: f32) {
        self.volume_target = volume.clamp(0.0, 1.0);
    }

    pub fn set_paused(&mut self, paused: bool) {
        self.paused = paused;
        // На паузе не тратим отсчёты на затухание, при запуске не теряем атаку.
        if self.direct {
            self.volume = if paused { 0.0 } else { self.volume_target };
        }
    }

    pub fn set_gain(&mut self, id: u64, gain: f32) {
        for deck in [self.current.as_mut(), self.leaving.as_mut()].into_iter().flatten() {
            if deck.id == id {
                deck.target = Some(gain);
            }
        }
        if let Some(next) = self.next.as_mut().filter(|d| d.id == id) {
            next.gain = gain;
            next.target = None;
        }
    }

    pub fn now(&self) -> Option<(u64, u64)> {
        self.current.as_ref().map(|d| (d.id, d.start + d.played))
    }

    pub fn next_id(&self) -> Option<u64> {
        self.next.as_ref().map(|d| d.id)
    }

    pub(crate) fn is_silent(&self) -> bool {
        self.paused && self.volume == 0.0
    }

    /// Исходная равномощная смесь для замеров, до обработки на выходе.
    pub fn render(&mut self, out: &mut [f32]) {
        self.mix(out, false);
    }

    pub fn render_output(&mut self, out: &mut [f32]) {
        self.mix(out, true);
    }

    fn mix(&mut self, out: &mut [f32], for_output: bool) {
        let frames = out.len() / 2;
        let mut done = 0;
        while done < frames {
            let until_blend = self.prepare_blend();
            if self.is_silent() {
                out[done * 2..].fill(0.0);
                return;
            }
            if self.current.is_none() {
                let Some(deck) = self.next.take() else {
                    out[done * 2..].fill(0.0);
                    return;
                };
                self.events.push(Event::Started(deck.id));
                self.current = Some(deck);
            }

            let mut n = (frames - done).min(BLOCK);
            if self.paused {
                // После затухания не расходуем трек до конца блока звуковой карты.
                n = n.min(((self.volume / self.volume_step).ceil() as usize).max(1));
            }
            if let Some(until) = until_blend {
                n = n.min(until.max(1) as usize);
            }
            if let Some(fade) = &self.fade {
                n = n.min((fade.len - fade.pos).max(1) as usize);
            }

            let current = self.current.as_mut().expect("текущий трек есть: проверено выше");
            // Перемотка во время затухания. Доигрывает только прежний поток,
            // новая позиция остаётся на первом отсчёте до снятия паузы.
            let held = self.paused && current.played == 0;
            if held && self.leaving.is_none() {
                self.volume = 0.0;
                out[done * 2..].fill(0.0);
                return;
            }
            let block = &mut out[done * 2..(done + n) * 2];
            let got = if held { 0 } else { current.source.fill_current(block) };
            block[got * 2..].fill(0.0);
            current.played += got as u64;
            let (c0, c1) = if self.direct { (1.0, 1.0) } else { ramp(current, n, self.gain_step) };
            let gain_current = |i: usize| c0 + (c1 - c0) * i as f32 / n as f32;

            let mut mixed = got;
            let mut fade_done = false;
            // `true` — доиграл сам, а не прерван
            let mut drop_leaving = None;
            if let (Some(leaving), Some(fade)) = (self.leaving.as_mut(), self.fade.as_mut()) {
                let got_leaving = leaving.source.fill(&mut self.scratch_leaving[..n * 2]);
                self.scratch_leaving[got_leaving * 2..n * 2].fill(0.0);
                leaving.played += got_leaving as u64;
                mixed = got.max(got_leaving);
                let (l0, l1) = ramp(leaving, n, self.gain_step);
                for i in 0..n {
                    let t = (fade.pos + i as u64) as f32 / fade.len as f32;
                    let a = gain_current(i) * fade_in(t);
                    let b = (l0 + (l1 - l0) * i as f32 / n as f32) * fade_out(t);
                    let v = step_volume(&mut self.volume, self.volume_target, self.paused, self.volume_step);
                    block[i * 2] = (block[i * 2] * a + self.scratch_leaving[i * 2] * b) * v;
                    block[i * 2 + 1] = (block[i * 2 + 1] * a + self.scratch_leaving[i * 2 + 1] * b) * v;
                }
                fade.pos += n as u64;
                fade_done = fade.pos >= fade.len || held && self.volume == 0.0;
                // Уходящий кончился раньше кривой: входящий доходит до полной по той же кривой
                if fade_done || got_leaving < n {
                    drop_leaving = Some(got_leaving < n || leaving.source.remaining() == Some(0));
                }
            } else if self.fade.is_none() && !self.paused && self.volume == self.volume_target && c0 == c1 {
                // Сохраняем порядок умножений и округление каждого отсчёта.
                if c0 != 1.0 || self.volume != 1.0 {
                    for sample in &mut block[..got * 2] {
                        *sample = *sample * c0 * self.volume;
                    }
                }
            } else {
                for i in 0..got {
                    let a = match &self.fade {
                        Some(fade) => gain_current(i) * fade_in((fade.pos + i as u64) as f32 / fade.len as f32),
                        None => gain_current(i),
                    };
                    let v = step_volume(&mut self.volume, self.volume_target, self.paused, self.volume_step);
                    block[i * 2] = block[i * 2] * a * v;
                    block[i * 2 + 1] = block[i * 2 + 1] * a * v;
                }
                if let Some(fade) = self.fade.as_mut() {
                    fade.pos += got as u64;
                    fade_done = fade.pos >= fade.len;
                }
            }
            if for_output && (self.leaving.is_some() || self.output_gain < 1.0) {
                self.protect_mix(&mut block[..mixed * 2]);
            }
            if let Some(natural) = drop_leaving {
                let leaving = self.leaving.take().expect("уходящий есть: проверено выше");
                if natural {
                    self.events.push(Event::Ended(leaving.id));
                }
                self.retired.push(leaving);
            }
            if fade_done {
                self.fade = None;
            }

            if !held && got < n {
                // Трек кончился: следующий начинается с этого же кадра — встык
                let ended = self.current.take().expect("текущий трек есть: проверено выше");
                self.events.push(Event::Ended(ended.id));
                self.retired.push(ended);
                // В последнем блоке могут остаться отсчёты уходящего трека.
                done += mixed;
                // Входящий короче сведения и следующего нет: уходящий доигрывает
                if self.next.is_none()
                    && let Some(leaving) = self.leaving.take()
                {
                    self.current = Some(leaving);
                    self.fade = None;
                    continue;
                }
                if self.next.is_none() {
                    self.events.push(Event::Drained);
                    out[done * 2..].fill(0.0);
                    return;
                }
                continue;
            }
            done += n;
        }
    }

    // Оба канала ослабляем одинаково. Для плавного входа смотрим вперёд
    // только в уже готовом блоке, не задерживая звук и не читая следующий.
    fn protect_mix(&mut self, block: &mut [f32]) {
        // Запас 2 дБ на пики между отсчётами. После стыка только отпускаем
        // ослабление, иначе громкий следующий трек может удерживать его до конца.
        const CEILING: f32 = 0.7943282;
        let ceiling = if self.leaving.is_some() { CEILING } else { f32::INFINITY };
        if self.output_gain == 1.0 && !block.iter().any(|v| v.abs() > ceiling) {
            return;
        }
        let frames = block.as_chunks_mut::<2>().0;
        let envelope = &mut self.scratch_leaving[..frames.len()];
        // Вход за 2 мс. На короткой перемотке отпускаем быстрее, чтобы
        // ослабление не тянулось за стыком. Полный ход занимает 20–80 мс.
        let attack = self.gain_step / 0.002;
        let release = self.fade.as_ref().map_or(0.0, |f| 1.0 / f.len as f32)
            .clamp(self.gain_step / 0.080, self.gain_step / 0.020);
        let mut gain = 1.0_f32;
        for ([l, r], limit) in frames.iter().zip(envelope.iter_mut()).rev() {
            gain = (gain + attack).min(1.0);
            let peak = l.abs().max(r.abs());
            if peak > ceiling {
                gain = gain.min(ceiling / peak);
            }
            *limit = gain;
        }
        for ([l, r], limit) in frames.iter_mut().zip(envelope) {
            self.output_gain = (self.output_gain + release).min(*limit);
            *l *= self.output_gain;
            *r *= self.output_gain;
        }
    }

    /// Сколько кадров до сведения. На самой границе сразу начинаем переход.
    fn prepare_blend(&mut self) -> Option<u64> {
        let next = self.next.as_ref()?;
        // Чтение дошло до конца или следующий стартует сразу после тишины.
        let left = match &self.current {
            Some(deck) => deck.source.remaining()?,
            None => 0,
        };
        next.source.prefetch();
        if self.direct || self.blend == 0 || self.fade.is_some() || self.paused || left == 0 {
            return None;
        }
        // Если следующий трек короче перехода, заканчиваем оба потока вместе.
        let overlap = next.source.remaining().map_or(self.blend, |n| n.min(self.blend));
        if left > overlap {
            return Some(left - overlap);
        }
        let next = self.next.take()?;
        self.events.push(Event::Started(next.id));
        self.leaving = self.current.replace(next);
        // Не дольше, чем осталось уходящему: иначе он кончится раньше кривой
        self.fade = Some(Fade { pos: 0, len: left });
        None
    }
}

/// Поправка трека в начале и конце куска: не дальше `step` за кадр.
fn ramp(deck: &mut Deck, n: usize, step: f32) -> (f32, f32) {
    let from = deck.gain;
    if let Some(target) = deck.target {
        let most = step * n as f32;
        if (target - from).abs() <= most {
            deck.gain = target;
            deck.target = None;
        } else {
            deck.gain = from + (target - from).clamp(-most, most);
        }
    }
    (from, deck.gain)
}

fn step_volume(volume: &mut f32, target: f32, paused: bool, step: f32) -> f32 {
    let goal = if paused { 0.0 } else { target };
    if *volume < goal {
        *volume = (*volume + step).min(goal);
    } else if *volume > goal {
        *volume = (*volume - step).max(goal);
    }
    *volume
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Level {
        value: f32,
        left: usize,
        known: bool,
    }

    impl Source for Level {
        fn fill(&mut self, out: &mut [f32]) -> usize {
            let n = (out.len() / 2).min(self.left);
            out[..n * 2].fill(self.value);
            self.left -= n;
            n
        }

        fn remaining(&self) -> Option<u64> {
            self.known.then_some(self.left as u64)
        }
    }

    fn deck(id: u64, value: f32, frames: usize, known: bool) -> Deck {
        Deck {
            id,
            source: Box::new(Level { value, left: frames, known }),
            gain: 1.0,
            target: None,
            start: 0,
            played: 0,
        }
    }

    fn render(mixer: &mut Mixer, frames: usize, chunk: usize) -> Vec<f32> {
        let mut all = vec![0.0; frames * 2];
        for part in all.chunks_mut(chunk * 2) {
            mixer.render(part);
        }
        all
    }

    fn left(samples: &[f32]) -> Vec<f32> {
        samples.iter().step_by(2).copied().collect()
    }

    /// Смена трека: сведение с прежним — только с переходом и пока звук есть; на беззвучной паузе прежний уходит сразу.
    #[test]
    fn switch_blends_only_when_there_is_something_to_hear() {
        let heard = |fade: u64, silent: bool| {
            let mut mixer = Mixer::new(48_000);
            mixer.switch(deck(1, 0.5, 100_000, true), 0);
            render(&mut mixer, 1_000, 256);
            if silent {
                mixer.set_volume(0.0);
                render(&mut mixer, 48_000, 256);
                mixer.set_paused(true);
            }
            // Новый трек — тишина: всё, что слышно, — от прежнего
            mixer.switch(deck(2, 0.0, 100_000, true), fade);
            mixer.set_paused(false);
            mixer.set_volume(1.0);
            left(&render(&mut mixer, 2_000, 256)).iter().any(|&v| v != 0.0)
        };
        assert!(heard(1_000, false), "переход на слышном — прежний затихает");
        assert!(!heard(0, false), "без перехода прежний уходит сразу");
        assert!(!heard(1_000, true), "на беззвучной паузе прежнему затихать некуда");
    }

    #[test]
    fn direct_cancels_an_active_transition_and_respects_volume() {
        let mut m = Mixer::new(48_000);
        m.switch(deck(1, 0.75, 4800, true), 0);
        m.switch(deck(2, -0.5, 4800, true), 1000);
        render(&mut m, 128, 128);
        m.set_volume(0.5);
        m.set_direct(true);
        assert_eq!(render(&mut m, 128, 64), vec![-0.25; 256]);
        assert!(m.leaving.is_none());
        assert_eq!(m.now(), Some((2, 256)));
    }

    #[test]
    fn direct_keeps_the_first_frame_and_joins_without_gain_or_fades() {
        let mut m = Mixer::new(48_000);
        m.set_blend(12000);
        m.set_paused(true);
        m.set_direct(true);
        m.switch(deck(1, 0.75, 4, true), 80);
        m.set_next(Some(deck(2, -0.5, 6, true)));
        m.set_gain(1, 0.125);
        m.set_gain(2, 0.25);
        assert_eq!(render(&mut m, 128, 16), vec![0.0; 256]);
        m.set_paused(false);
        assert_eq!(left(&render(&mut m, 7, 3)), [0.75, 0.75, 0.75, 0.75, -0.5, -0.5, -0.5]);
        m.set_paused(true);
        assert_eq!(m.now(), Some((2, 3)));
        assert_eq!(render(&mut m, 16, 8), vec![0.0; 32]);
        assert_eq!(m.now(), Some((2, 3)));
        m.set_paused(false);
        m.switch(deck(3, 0.125, 10, true), 80);
        assert_eq!(left(&render(&mut m, 1, 1)), [0.125]);
        m.set_volume(0.0);
        m.set_paused(true);
        m.set_paused(false);
        assert_eq!(left(&render(&mut m, 1, 1)), [0.0]);
        m.stop();
        m.set_volume(1.0);
        m.set_paused(false);
        m.set_direct(false);
        m.switch(deck(4, 0.5, 4800, true), 0);
        assert_eq!(left(&render(&mut m, 1, 1)), [0.0]);
    }

    /// Трек с тишины начинается не рывком: первый отсчёт (он не ноль) без входа слышен щелчком.
    #[test]
    fn start_from_silence_fades_in() {
        let mut mixer = Mixer::new(48_000);
        mixer.switch(deck(1, 0.5, 4_800, true), 0);
        let out = left(&render(&mut mixer, 4_800, 256));
        assert!(out[0].abs() < 1e-6, "первый отсчёт — тишина, а не половина");
        assert!(out[1_440] > 0.2 && out[1_440] < 0.5, "середина входа — между");
        assert!(out[2_879] > 0.4999, "через 60 мс — полный уровень");
        assert!(out[2_880..].iter().all(|&v| (v - 0.5).abs() < 1e-6));
    }

    #[test]
    fn tracks_join_without_a_gap() {
        let mut mixer = Mixer::new(48_000);
        mixer.enter = 0; // вход с тишины здесь не про сведение
        mixer.switch(deck(1, 0.25, 1000, true), 0);
        mixer.set_next(Some(deck(2, 0.5, 1000, true)));
        // Кусок нарочно не кратен длине трека: стык внутри куска
        let out = left(&render(&mut mixer, 2100, 333));
        assert!(out[..1000].iter().all(|&v| v == 0.25));
        assert!(out[1000..2000].iter().all(|&v| v == 0.5), "после стыка — сразу второй, без тишины");
        assert!(out[2000..].iter().all(|&v| v == 0.0));
        assert_eq!(
            mixer.events,
            [Event::Started(1), Event::Ended(1), Event::Started(2), Event::Ended(2), Event::Drained]
        );
    }

    #[test]
    fn short_tracks_keep_their_frames_across_block_boundaries() {
        for chunk in [128, 512, 1024] {
            let mut mixer = Mixer::new(48_000);
            mixer.switch(deck(1, 0.25, 1200, true), 0);
            mixer.set_next(Some(deck(2, 0.5, 4800, true)));
            let joined = left(&render(&mut mixer, 6001, chunk));
            assert!(joined[1..6000].iter().all(|&v| v > 0.0));
            assert_eq!(joined[6000], 0.0);

            for known in [true, false] {
                let mut mixer = Mixer::new(48_000);
                mixer.set_blend(48_000);
                mixer.switch(deck(1, 0.25, 96_000, true), 0);
                mixer.set_next(Some(deck(2, 0.0, 47_800, known)));
                let tail = left(&render(&mut mixer, 96_001, chunk));
                assert!(tail[95_800..96_000].iter().all(|&v| v > 0.0));
                assert_eq!(tail[96_000], 0.0);
                assert_eq!(mixer.events.last(), Some(&Event::Drained));
            }
        }
    }

    #[test]
    fn unknown_length_still_joins_seamlessly() {
        let mut mixer = Mixer::new(48_000);
        mixer.enter = 0; // вход с тишины здесь не про сведение
        mixer.set_blend(400);
        mixer.switch(deck(1, 0.25, 1000, false), 0);
        mixer.set_next(Some(deck(2, 0.5, 1000, true)));
        let out = left(&render(&mut mixer, 2000, 256));
        assert!(out[..1000].iter().all(|&v| v == 0.25));
        assert!(out[1000..].iter().all(|&v| v == 0.5));
    }

    #[test]
    fn short_last_track_inside_a_blend_lets_the_leaving_one_finish() {
        let mut mixer = Mixer::new(48_000);
        mixer.switch(deck(1, 0.5, 4_000, true), 0);
        render(&mut mixer, 1_000, 256);
        mixer.switch(deck(2, 0.5, 300, true), 2_000);
        let out = render(&mut mixer, 6_000, 256);
        assert!(out[2_000 * 2..2_400 * 2].iter().any(|&v| v != 0.0), "хвост уходящего слышен");
        assert!(mixer.events.iter().any(|e| matches!(e, Event::Drained)));
    }

    #[test]
    fn blend_follows_the_equal_power_curve() {
        let mut mixer = Mixer::new(48_000);
        mixer.enter = 0; // вход с тишины здесь не про сведение
        mixer.set_blend(400);
        mixer.switch(deck(1, 1.0, 1000, true), 0);
        mixer.set_next(Some(deck(2, 1.0, 2000, true)));
        let out = left(&render(&mut mixer, 2400, 128));
        assert!(out[..600].iter().all(|&v| v == 1.0));
        // Во время — сумма кривых: cos + sin, на середине √2
        for i in 0..400 {
            let t = i as f32 / 400.0;
            let want = fade_out(t) + fade_in(t);
            assert!((out[600 + i] - want).abs() < 1e-5, "кадр {i}: {} против {want}", out[600 + i]);
        }
        assert!((out[800] - std::f32::consts::SQRT_2).abs() < 1e-3);
        assert!(out[1000..2400].iter().all(|&v| v == 1.0));
        assert_eq!(mixer.events[..3], [Event::Started(1), Event::Started(2), Event::Ended(1)]);
    }

    #[test]
    fn output_protects_manual_and_automatic_joins_then_releases() {
        for automatic in [false, true] {
            for chunk in [1, 127, 1024, 4096] {
                let mut m = Mixer::new(48_000);
                m.switch(deck(1, -1.0, 4800, true), 0);
                m.render_output(&mut [0.; 3600 * 2]);
                let next = deck(2, -1.0, 10_000, true);
                if automatic {
                    m.set_blend(1200);
                    m.set_next(Some(next));
                } else {
                    m.switch(next, 1200);
                }
                let mut out = vec![0.; 6000 * 2];
                for block in out.chunks_mut(chunk * 2) {
                    m.render_output(block);
                }
                assert!(out[..2400].iter().all(|&v| (-0.795..-0.7).contains(&v)));
                assert!(out[2400..].windows(2).all(|p| p[0] >= p[1]));
                assert_eq!(out.last(), Some(&-1.0));
                assert_eq!(m.now(), Some((2, 6000)));
            }
        }
    }

    #[test]
    fn output_links_stereo_and_leaves_quiet_mixes_and_direct_playback_alone() {
        let mut m = Mixer::new(48_000);
        m.switch(deck(1, 0.25, 8000, true), 0);
        m.switch(deck(2, 0.125, 8000, true), 400);
        let mut out = [0.; 800];
        m.render_output(&mut out);
        for (i, pair) in out.chunks_exact(2).enumerate() {
            let t = i as f32 / 400.0;
            assert_eq!(pair, [0.25 * fade_out(t) + 0.125 * fade_in(t); 2]);
        }
        m.switch(deck(3, 1.0, 8000, true), 400);
        let mut stereo = [0.25, -1.4, 0.125, -0.5];
        m.protect_mix(&mut stereo);
        assert!(stereo[1].abs() < 0.795);
        assert!((stereo[0] * 1.4 + stereo[1] * 0.25).abs() < 1e-6);
        m.set_direct(true);
        m.render_output(&mut out);
        assert_eq!(out, [1.; 800]);
    }

    #[test]
    fn blend_is_shortened_to_what_is_left() {
        let mut mixer = Mixer::new(48_000);
        mixer.enter = 0; // вход с тишины здесь не про сведение
        mixer.set_blend(400);
        mixer.switch(deck(1, 1.0, 300, true), 0);
        render(&mut mixer, 200, 200);
        mixer.set_next(Some(deck(2, 1.0, 1000, true)));
        let out = left(&render(&mut mixer, 300, 64));
        assert!((out[0] - 1.0).abs() < 1e-5, "начало перехода: только уходящий");
        assert!((out[50] - (fade_out(0.5) + fade_in(0.5))).abs() < 1e-5);
        assert!(out[100..].iter().all(|&v| v == 1.0));
    }

    #[test]
    fn each_track_keeps_its_own_gain_through_the_blend() {
        let mut mixer = Mixer::new(48_000);
        mixer.enter = 0; // вход с тишины здесь не про сведение
        mixer.set_blend(100);
        let mut a = deck(1, 1.0, 200, true);
        a.gain = 0.5;
        let mut b = deck(2, 1.0, 400, true);
        b.gain = 0.25;
        mixer.switch(a, 0);
        mixer.set_next(Some(b));
        let out = left(&render(&mut mixer, 400, 50));
        assert!(out[..100].iter().all(|&v| v == 0.5));
        let t = 0.3;
        assert!((out[130] - (0.5 * fade_out(t) + 0.25 * fade_in(t))).abs() < 1e-5);
        assert!(out[200..].iter().all(|&v| v == 0.25));
    }

    #[test]
    fn new_gain_arrives_smoothly_while_playing() {
        let rate = 1000;
        let mut mixer = Mixer::new(rate);
        mixer.switch(deck(1, 1.0, 5000, true), 0);
        mixer.set_next(Some(deck(2, 1.0, 100, true)));
        render(&mut mixer, 100, 50);
        // Играющий: к 0,5 не рывком, а по ~1/1000 за кадр
        mixer.set_gain(1, 0.5);
        mixer.set_gain(2, 0.25);
        let out = left(&render(&mut mixer, 1000, 50));
        assert!(out.windows(2).all(|w| (w[0] - w[1]).abs() <= 1.0 / rate as f32 + 1e-6));
        assert!((out[100] - 0.9).abs() < 0.01, "{}", out[100]);
        assert!(out[600..].iter().all(|&v| v == 0.5));
        assert_eq!(mixer.next.as_ref().map(|d| d.gain), Some(0.25));
    }

    #[test]
    fn switch_by_button_fades_quickly_and_keeps_next() {
        let mut mixer = Mixer::new(48_000);
        mixer.switch(deck(1, 1.0, 10_000, true), 0);
        mixer.set_next(Some(deck(3, 0.1, 10_000, true)));
        render(&mut mixer, 500, 500);
        mixer.switch(deck(2, 1.0, 10_000, true), 100);
        let out = left(&render(&mut mixer, 300, 300));
        assert!((out[50] - (fade_out(0.5) + fade_in(0.5))).abs() < 1e-5);
        assert!(out[100..].iter().all(|&v| v == 1.0));
        assert_eq!(mixer.now(), Some((2, 300)));
        assert_eq!(mixer.next_id(), Some(3), "«следующий» остался на месте");
        assert!(mixer.retired.iter().any(|d| d.id == 1));
    }

    #[test]
    fn pause_and_volume_move_smoothly() {
        let rate = 1000;
        let mut mixer = Mixer::new(rate);
        mixer.enter = 0; // вход с тишины здесь не про сведение
        mixer.switch(deck(1, 1.0, 100_000, true), 0);
        mixer.set_volume(0.5);
        let out = left(&render(&mut mixer, 40, 40));
        assert!(out[0] > 0.9 && out[0] < 1.0, "громкость не прыгает разом");
        assert!(out[30..].iter().all(|&v| (v - 0.5).abs() < 1e-6));
        mixer.set_paused(true);
        let out = left(&render(&mut mixer, 40, 40));
        assert!(out[0] > 0.4, "пауза гасит плавно");
        assert!(out[20..].iter().all(|&v| v == 0.0));
        let (_, played) = mixer.now().unwrap();
        render(&mut mixer, 100, 100);
        assert_eq!(mixer.now().unwrap().1, played, "на паузе трек не тратится");
        mixer.set_paused(false);
        let out = left(&render(&mut mixer, 40, 40));
        assert!(out[0] < 0.1 && out[30] == 0.5, "с паузы — тоже плавно");
    }

    #[test]
    fn rapid_switches_never_play_a_skipped_track() {
        let mut start = Mixer::new(1_000);
        start.switch_queued(deck(1, -0.5, 2_000, true), 200);
        start.switch_queued(deck(2, 0.2, 2_000, true), 200);
        let out = render(&mut start, 70, 32);
        assert_eq!(out[0], 0.0);
        assert!(out.iter().all(|&v| v >= 0.0));
        assert_eq!(out[120], 0.2);
        for paused in [false, true] {
            let mut mixer = Mixer::new(1_000);
            mixer.switch(deck(1, 0.4, 2_000, true), 0);
            render(&mut mixer, 100, 25);
            mixer.set_paused(paused);
            // Обе команды пришли до следующего запроса данных звуковой картой.
            mixer.switch_queued(deck(2, -0.5, 2_000, true), 200);
            mixer.switch_queued(deck(3, 0.2, 2_000, true), 15);
            let out = render(&mut mixer, 60, 30);
            assert!(out[0] > 0.35 && out.iter().all(|&v| v >= 0.0));
            assert_eq!(mixer.now(), Some((3, if paused { 0 } else { 60 })));
            assert!(mixer.retired.iter().any(|d| d.id == 2 && d.played == 0));
        }
    }

    #[test]
    fn pause_stops_at_silence_even_in_a_large_block() {
        for chunk in [1, 128, 1024] {
            let mut mixer = Mixer::new(1_000);
            mixer.switch(deck(1, 0.4, 500, true), 0);
            mixer.set_next(Some(deck(2, 0.2, 2_000, true)));
            render(&mut mixer, 100, chunk);
            mixer.set_paused(true);
            let out = render(&mut mixer, 1024, chunk);
            assert!(out[40..].iter().all(|&v| v == 0.0));
            assert_eq!(mixer.now(), Some((1, 120)));
            assert_eq!(mixer.next_id(), Some(2));
            mixer.set_paused(false);
            render(&mut mixer, 50, chunk);
            assert_eq!(mixer.now(), Some((1, 170)));
        }
    }

    #[test]
    fn seek_during_pause_fades_only_the_old_source() {
        let mut mixer = Mixer::new(1_000);
        mixer.switch(deck(1, 0.5, 1_000, true), 0);
        render(&mut mixer, 200, 30);
        mixer.set_paused(true);
        for fade in [15, 200] {
            let mut target = deck(2, -0.5, 1_000, true);
            target.start = 500;
            mixer.switch(target, fade);
            let out = left(&render(&mut mixer, 80, 8));
            assert!(out[0] > 0.4 && out.iter().all(|v| *v >= 0.0));
            assert!(out[21..].iter().all(|v| *v == 0.0));
            assert_eq!(mixer.now(), Some((2, 500)));
            mixer.set_paused(false);
            let out = left(&render(&mut mixer, 80, 8));
            assert!(out[0] < 0.0 && out[0] > -0.1 && out[79] == -0.5);
            mixer.switch(deck(1, 0.5, 1_000, true), 0);
            render(&mut mixer, 50, 8);
            mixer.set_paused(true);
        }
    }

    #[test]
    fn stop_retires_everything() {
        let mut mixer = Mixer::new(48_000);
        mixer.switch(deck(1, 1.0, 100, true), 0);
        mixer.set_next(Some(deck(2, 1.0, 100, true)));
        mixer.stop();
        assert_eq!(mixer.retired.len(), 2);
        let out = render(&mut mixer, 10, 10);
        assert!(out.iter().all(|&v| v == 0.0));
    }
}
