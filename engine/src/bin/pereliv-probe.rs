//! Проба движка из командной строки — очередь 0 «Перелива».
//!   pereliv-probe formats ФАЙЛЫ…   прочитать целиком: частота, длина, скорость
//!   pereliv-probe measure ФАЙЛЫ…   замер R128 против поправки из тега
//!   pereliv-probe mix [--blend С] [--tail С] [--rate Гц] --out ФАЙЛ.wav ФАЙЛЫ…
//!                                  свести треки в WAV; --tail — от каждого
//!                                  трека (кроме первого) только хвост
//!   pereliv-probe info ФАЙЛЫ…      теги и обложка
//!   pereliv-probe pcmhash ФАЙЛЫ…   отпечаток всего звука (сверка до и после записи)
//!   pereliv-probe writegain --volume ДБ ФАЙЛЫ…   записать поправку в тег
//!   pereliv-probe edit [--album А] [--cover ФАЙЛ.jpg | --no-cover] ФАЙЛЫ…
//!                                  поправить альбом и обложку
//!   pereliv-probe play [--blend С] [--volume Д] [--seconds С] [--break-at С [--break-rate]] ФАЙЛЫ…
//!                                  сыграть через звуковую карту; --break-at —
//!                                  на этой секунде будто карта пропала (и
//!                                  вернулась с другой частотой)

use std::path::{Path, PathBuf};
use std::time::Instant;

use pereliv_engine::feed::Feed;
use pereliv_engine::loudness::{self, db_to_amplitude};
use pereliv_engine::mix::{Deck, Event, Mixer};
use pereliv_engine::player::Player;
use pereliv_engine::resample::Stream;
use pereliv_engine::wav::write_wav;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let Some((command, rest)) = args.split_first() else {
        eprintln!("команды: formats, measure, mix, play");
        std::process::exit(2);
    };
    let options = Options::parse(rest);
    match command.as_str() {
        "formats" => formats(&options),
        "measure" => measure(&options),
        "mix" => mix(&options),
        "play" => play(&options),
        "info" => info(&options),
        "pcmhash" => pcm_hash(&options),
        "writegain" => write_gain(&options),
        "edit" => edit(&options),
        other => {
            eprintln!("нет такой команды: {other}");
            std::process::exit(2);
        }
    }
}

struct Options {
    files: Vec<PathBuf>,
    blend: f64,
    tail: Option<f64>,
    rate: u32,
    volume: Option<f32>,
    seconds: Option<f64>,
    out: Option<PathBuf>,
    break_at: Option<f64>,
    break_rate: bool,
    album: Option<String>,
    cover: Option<Option<PathBuf>>,
}

impl Options {
    fn parse(args: &[String]) -> Options {
        let mut o = Options {
            files: Vec::new(),
            blend: 8.0,
            tail: None,
            rate: 48_000,
            volume: None,
            seconds: None,
            out: None,
            break_at: None,
            break_rate: false,
            album: None,
            cover: None,
        };
        let mut it = args.iter();
        while let Some(arg) = it.next() {
            let mut value = || it.next().expect("у ключа нет значения").clone();
            match arg.as_str() {
                "--blend" => o.blend = value().parse().expect("--blend: секунды"),
                "--tail" => o.tail = Some(value().parse().expect("--tail: секунды")),
                "--rate" => o.rate = value().parse().expect("--rate: Гц"),
                "--volume" => o.volume = Some(value().parse().expect("--volume: от 0 до 1")),
                "--seconds" => o.seconds = Some(value().parse().expect("--seconds: секунды")),
                "--out" => o.out = Some(PathBuf::from(value())),
                "--break-at" => o.break_at = Some(value().parse().expect("--break-at: секунды")),
                "--break-rate" => o.break_rate = true,
                "--album" => o.album = Some(value()),
                "--cover" => o.cover = Some(Some(PathBuf::from(value()))),
                "--no-cover" => o.cover = Some(None),
                _ => o.files.push(PathBuf::from(arg)),
            }
        }
        o
    }
}

fn name(path: &Path) -> String {
    path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
}

fn formats(o: &Options) {
    println!("частота каналы | по заголовку → прочитано (при {} Гц) | скорость | файл", o.rate);
    for path in &o.files {
        let reader = match pereliv_engine::decode::Reader::open(path) {
            Ok(r) => r,
            Err(e) => {
                println!("ОШИБКА {e} | {}", name(path));
                continue;
            }
        };
        let (rate, channels) = (reader.rate, reader.channels);
        let started = Instant::now();
        let mut stream = match Stream::from_reader(reader, o.rate) {
            Ok(s) => s,
            Err(e) => {
                println!("ОШИБКА {e} | {}", name(path));
                continue;
            }
        };
        let expected = stream.frames;
        let mut buf = vec![0.0; 4096 * 2];
        let mut total = 0u64;
        let mut error = None;
        loop {
            match stream.fill(&mut buf) {
                Ok(n) => {
                    total += n as u64;
                    if n < 4096 {
                        break;
                    }
                }
                Err(e) => {
                    error = Some(e);
                    break;
                }
            }
        }
        let took = started.elapsed().as_secs_f64();
        let speed = total as f64 / o.rate as f64 / took;
        let header = expected.map_or("?".into(), |f| f.to_string());
        let mark = match (expected, &error) {
            (_, Some(e)) => format!(" ОШИБКА {e}"),
            (Some(f), None) if f.abs_diff(total) > 1 => format!(" расхождение {} кадров", total as i64 - f as i64),
            _ => String::new(),
        };
        println!("{rate:>6} {channels} | {header} → {total}{mark} | ×{speed:.0} | {}", name(path));
    }
}

fn measure(o: &Options) {
    println!("LUFS | пик дБ | поправка | из тега | разница | время | файл");
    for path in &o.files {
        let started = Instant::now();
        let tag = pereliv_engine::decode::Reader::open_metadata(path).ok().and_then(|r| r.tag_gain_db);
        match loudness::measure(path) {
            Ok(m) => {
                let gain = m.gain_db();
                let (tag_text, diff) = match tag {
                    Some(t) => (format!("{t:+.2}"), format!("{:+.2}", gain - t)),
                    None => ("—".into(), "—".into()),
                };
                println!(
                    "{:.2} | {:.2} | {gain:+.1} | {tag_text} | {diff} | {:.1} с | {}",
                    m.lufs,
                    m.peak_db,
                    started.elapsed().as_secs_f64(),
                    name(path)
                );
            }
            Err(e) => println!("ОШИБКА {e} | {}", name(path)),
        }
    }
}

fn gain_for(path: &Path) -> Option<(f64, &'static str)> {
    let tag = pereliv_engine::decode::Reader::open_metadata(path).ok()?.tag_gain_db;
    match tag {
        Some(db) => Some((db, "тег")),
        None => Some((loudness::measure(path).ok()?.gain_db(), "замер")),
    }
}

#[cfg(all(test, feature = "zvell"))]
#[test]
fn zvell_gain_comes_from_metadata() {
    // Один кадр тишины дал бы 0 дБ при замере.
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/data/replaygain.zvell");
    assert_eq!(gain_for(&path), Some((-4.25, "тег")));
}

fn tail_start(path: &Path, tail: Option<f64>) -> f64 {
    let Some(tail) = tail else { return 0.0 };
    let Ok(reader) = pereliv_engine::decode::Reader::open(path) else { return 0.0 };
    let Some(frames) = reader.frames else { return 0.0 };
    (frames as f64 / reader.rate as f64 - tail).max(0.0)
}

fn deck_for(id: u64, path: &Path, rate: u32, tail: Option<f64>) -> Option<(Deck, String)> {
    let (gain_db, origin) = gain_for(path)?;
    let from = tail_start(path, tail);
    let feed = Feed::open(path, rate, from).ok()?.waiting();
    let deck = Deck {
        id,
        source: Box::new(feed),
        gain: db_to_amplitude(gain_db),
        target: None,
        start: (from * rate as f64).round() as u64,
        played: 0,
    };
    Some((deck, format!("{gain_db:+.1} дБ ({origin}), с {from:.1} с")))
}

fn mix(o: &Options) {
    let out_path = o.out.clone().expect("mix: нужен --out ФАЙЛ.wav");
    let mut mixer = Mixer::new(o.rate);
    mixer.set_blend((o.blend * o.rate as f64) as u64);
    let mut queue = Vec::new();
    for (i, path) in o.files.iter().enumerate() {
        let tail = if i == 0 { None } else { o.tail };
        match deck_for(i as u64, path, o.rate, tail) {
            Some((deck, about)) => {
                println!("{i}: {about} | {}", name(path));
                queue.push(deck);
            }
            None => println!("{i}: не открылся | {}", name(path)),
        }
    }
    let mut queue = queue.into_iter();
    let Some(first) = queue.next() else {
        eprintln!("mix: ни один файл не открылся — сводить нечего");
        std::process::exit(1);
    };
    mixer.switch(first, 0);
    mixer.set_next(queue.next());

    let started = Instant::now();
    let mut out = Vec::new();
    let mut block = vec![0.0; 512 * 2];
    let limit = o.seconds.map(|s| (s * o.rate as f64) as usize);
    let mut joins = Vec::new();
    loop {
        mixer.render_output(&mut block);
        let at = out.len() / 2;
        out.extend_from_slice(&block);
        let mut drained = false;
        for event in mixer.events.drain(..) {
            match event {
                Event::Started(id) => joins.push((id, at)),
                Event::Drained => drained = true,
                Event::Ended(_) | Event::Reset | Event::NoOutput | Event::OutputBack => {}
            }
        }
        mixer.retired.clear();
        if mixer.next_id().is_none() {
            mixer.set_next(queue.next());
        }
        if drained || limit.is_some_and(|l| out.len() / 2 >= l) {
            break;
        }
    }
    let took = started.elapsed().as_secs_f64();
    let seconds = out.len() as f64 / 2.0 / o.rate as f64;
    for (id, at) in &joins {
        println!("трек {id} зазвучал на {:.2} с", *at as f64 / o.rate as f64);
    }
    // Провалы: подряд больше 10 мс полной тишины где-то кроме самого конца
    let quiet = longest_silence(&out);
    println!(
        "сведено {seconds:.1} с за {took:.1} с (×{:.0}); самая длинная тишина {:.1} мс на {:.2} с; пик {:.3}",
        seconds / took,
        quiet.0 as f64 * 1000.0 / o.rate as f64,
        quiet.1 as f64 / o.rate as f64,
        out.iter().fold(0.0f32, |m, v| m.max(v.abs()))
    );
    write_wav(&out_path, o.rate, &out);
    println!("записано: {}", out_path.display());
}

/// Самый длинный отрезок полной тишины (кроме хвоста после конца): длина и начало, в кадрах.
fn longest_silence(stereo: &[f32]) -> (usize, usize) {
    let frames = stereo.len() / 2;
    let last_sound = (0..frames).rev().find(|&i| stereo[i * 2] != 0.0 || stereo[i * 2 + 1] != 0.0);
    let Some(last_sound) = last_sound else { return (frames, 0) };
    let (mut best, mut best_at, mut run, mut run_at) = (0, 0, 0, 0);
    for i in 0..=last_sound {
        if stereo[i * 2] == 0.0 && stereo[i * 2 + 1] == 0.0 {
            if run == 0 {
                run_at = i;
            }
            run += 1;
            if run > best {
                best = run;
                best_at = run_at;
            }
        } else {
            run = 0;
        }
    }
    (best, best_at)
}

fn play(o: &Options) {
    let mut player = match Player::new() {
        Ok(p) => p,
        Err(e) => {
            eprintln!("{e}");
            std::process::exit(1);
        }
    };
    let volume = o.volume.unwrap_or(1.0);
    println!("частота карты {} Гц, сведение {} с, громкость {volume}", player.rate(), o.blend);
    player.set_volume(volume);
    player.set_blend(o.blend);
    let tracks: Vec<(PathBuf, f64, f64)> = o
        .files
        .iter()
        .filter_map(|path| {
            let (gain, _) = gain_for(path)?;
            Some((path.clone(), gain, tail_start(path, o.tail)))
        })
        .collect();
    let mut ids = Vec::new();
    let started = Instant::now();
    let mut queue = tracks.iter();
    let Some((first, gain, from)) = queue.next() else { return };
    let id = if *from > 0.0 { player.seek(first, *gain, *from) } else { player.play(first, *gain) };
    ids.push((id.expect("первый трек не открылся"), first.clone()));
    let mut queue_next = |player: &mut Player, ids: &mut Vec<(u64, PathBuf)>| {
        if let Some((path, gain, _)) = queue.next()
            && let Ok(Some(id)) = player.set_next(Some((path, *gain))) {
                ids.push((id, path.clone()));
            }
    };
    queue_next(&mut player, &mut ids);
    let mut last_print = Instant::now();
    let mut break_at = o.break_at;
    loop {
        std::thread::sleep(std::time::Duration::from_millis(50));
        if break_at.is_some_and(|s| started.elapsed().as_secs_f64() >= s) {
            break_at = None;
            println!("{:7.2} с: выход сломан нарочно", started.elapsed().as_secs_f64());
            player.break_output(o.break_rate);
        }
        let mut drained = false;
        for event in player.poll() {
            let at = started.elapsed().as_secs_f64();
            match event {
                Event::Started(id) => {
                    let name = ids.iter().find(|(i, _)| *i == id).map(|(_, p)| name(p)).unwrap_or_default();
                    println!("{at:7.2} с: зазвучал {id} — {name}");
                    queue_next(&mut player, &mut ids);
                }
                Event::Ended(id) => println!("{at:7.2} с: доиграл {id}"),
                Event::Drained => drained = true,
                // Пробе хватает строки: треки сброшены, дальше тишина
                Event::Reset => println!("{at:7.2} с: выход открыт заново с другой частотой"),
                Event::NoOutput => println!("{at:7.2} с: выхода звука нет"),
                Event::OutputBack => println!("{at:7.2} с: выход звука вернулся"),
            }
        }
        if last_print.elapsed().as_secs_f64() >= 5.0 {
            last_print = Instant::now();
            if let Some((id, pos)) = player.now() {
                println!("{:7.2} с: играет {id}, место {pos:.1} с", started.elapsed().as_secs_f64());
            }
        }
        if drained || o.seconds.is_some_and(|s| started.elapsed().as_secs_f64() >= s) {
            break;
        }
    }
    player.stop();
    std::thread::sleep(std::time::Duration::from_millis(100));
    player.poll();
}

fn info(o: &Options) {
    for path in &o.files {
        match pereliv_engine::info::read_info(path) {
            Ok(i) => {
                let cover = match pereliv_engine::info::read_cover(path) {
                    Ok(Some((bytes, kind))) => format!("{kind} {} КБ", bytes.len() / 1024),
                    _ => "нет".into(),
                };
                println!(
                    "{} — {} | альбом {} ({}) | {} | {:.1} с | {:?} дБ | обложка {cover} | {}",
                    i.artist.as_deref().unwrap_or("?"),
                    i.title.as_deref().unwrap_or("?"),
                    i.album.as_deref().unwrap_or("?"),
                    i.year.as_deref().unwrap_or("?"),
                    i.genre.as_deref().unwrap_or("—"),
                    i.seconds.unwrap_or(0.0),
                    i.gain_db,
                    name(path)
                );
            }
            Err(e) => println!("ОШИБКА {e} | {}", name(path)),
        }
    }
}

fn pcm_hash(o: &Options) {
    for path in &o.files {
        match pereliv_engine::decode::fingerprint(path) {
            Ok((samples, hash)) => println!("{hash:016x} {samples} | {}", name(path)),
            Err(e) => println!("ОШИБКА {e} | {}", name(path)),
        }
    }
}

fn edit(o: &Options) {
    let cover = o.cover.as_ref().map(|c| c.as_ref().map(|p| std::fs::read(p).expect("--cover: файл не читается")));
    let edit = pereliv_engine::tags::Edit { album: o.album.clone(), cover, ..Default::default() };
    for path in &o.files {
        match pereliv_engine::tags::write_tags(path, &edit) {
            Ok(()) => println!("записано | {}", name(path)),
            Err(e) => println!("{e} | {}", name(path)),
        }
    }
}

fn write_gain(o: &Options) {
    let Some(volume) = o.volume else {
        eprintln!("writegain: нужен --volume ДБ (без него записалось бы +1.00 дБ)");
        std::process::exit(2);
    };
    let db = volume as f64;
    for path in &o.files {
        match pereliv_engine::tags::write_track_gain(path, db) {
            Ok(()) => println!("записано {db:+.2} | {}", name(path)),
            Err(e) => println!("{e} | {}", name(path)),
        }
    }
}
