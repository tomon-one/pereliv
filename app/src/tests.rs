use super::*;
use std::time::{Duration, Instant};

pub(crate) struct TestDevice {
    path: PathBuf,
    _exclusive: std::sync::MutexGuard<'static, ()>,
}

impl Drop for TestDevice {
    fn drop(&mut self) {
        if let Err(e) = std::fs::remove_file(&self.path) { eprintln!("Тестовая ALSA: {e}"); }
    }
}

pub(crate) fn fake_device() -> Result<TestDevice> {
    use std::io::Write;
    static EXCLUSIVE: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let guard = EXCLUSIVE.lock().unwrap_or_else(|e| e.into_inner());
    let path = std::env::temp_dir().join("pereliv-test-alsa");
    assert_eq!(std::env::var_os("FAKE_DEV").as_deref(), Some(path.as_os_str()));
    let mut file = std::fs::File::create_new(&path)?;
    let device = TestDevice { path, _exclusive: guard };
    file.write_all(b"up 48000\n")?;
    Ok(device)
}

fn load_profile(dir: &Path, folder: &Path) -> Result<(Profile, Vec<Track>)> {
    let mut profile = Profile::open(dir)?;
    let tracks = profile.load_tracks(&mut library::initial(folder)?)?;
    Ok((profile, tracks))
}

#[test]
fn repeat_and_manual_skip_have_different_boundaries() {
    let mut queue = Queue::library(3);
    queue.select(2);
    assert_eq!(queue.following(false, 0), None);
    assert_eq!(queue.following(true, 0), None);
    queue.repeat = Repeat::All;
    assert_eq!(queue.following(false, 0), Some(0));
    assert_eq!(queue.following(false, 3), None);
    queue.repeat = Repeat::One;
    assert_eq!(queue.following(false, 0), Some(2));
    assert_eq!(queue.following(false, 1), None);
    assert_eq!(queue.following(true, 0), Some(0));
}

#[test]
fn repeat_all_wraps_after_the_last_track_disappears() {
    let mut queue = Queue::library(3);
    queue.select(2);
    queue.rebind(|i| (i < 2).then_some(i), Some(vec![0, 1]), 2);
    assert_eq!(queue.following(true, 0), None);
    queue.repeat = Repeat::All;
    assert_eq!(queue.following(true, 0), Some(0));
    assert_eq!(queue.following(true, 1), Some(1));
    assert_eq!(queue.following(true, 2), None);
    queue.select(0);
    assert_eq!(queue.tracks(), [0, 1]);
}

#[test]
fn previous_follows_edited_order_without_changing_revision() {
    let mut queue = Queue::library(1000);
    queue.move_track(50, 998).unwrap();
    queue.select(999);
    let revision = queue.revision;
    for wanted in [50, 998, 997] {
        queue.select(queue.previous(false));
        assert_eq!(queue.current(), wanted);
        assert_eq!(queue.revision, revision);
    }
    assert_eq!(queue.heard().collect::<Vec<_>>(), [0, 999, 50, 998]);
}

#[test]
fn reorder_tracks_by_identity_and_keep_current() {
    let mut queue = Queue::library(5);
    queue.select(2);
    queue.move_track(4, 3).unwrap();
    assert_eq!(queue.following(false, 0), Some(4));
    queue.move_track(2, 0).unwrap();
    assert_eq!(queue.current(), 2);
    assert_eq!(queue.following(false, 0), Some(0));
    queue.put(3, true);
    queue.put(0, false);
    queue.remove(2);
    queue.remove(1);
    assert_eq!(queue.tracks(), [2, 3, 4, 0]);
    assert!(queue.move_track(0, 4).is_err());
    assert!(queue.continue_from(vec![1, 1], 5).is_err());
    assert!(queue.continue_from(vec![5], 5).is_err());
    assert_eq!(queue.tracks(), [2, 3, 4, 0]);
}

#[test]
fn shuffle_keeps_history_and_restores_edited_membership() {
    let mut queue = Queue::library(6);
    queue.select(1);
    queue.select(2);
    queue.toggle_shuffle();
    assert_eq!(&queue.tracks()[..3], [0, 1, 2]);
    queue.shuffle_upcoming();
    assert_eq!(&queue.tracks()[..3], [0, 1, 2]);
    queue.remove(4);
    queue.put(6, true);
    queue.toggle_shuffle();
    assert_eq!(queue.tracks(), [0, 1, 2, 3, 5, 6]);
    assert_eq!(queue.current(), 2);
}

#[test]
fn switching_source_finishes_and_drops_the_outside_track() {
    let mut queue = Queue::library(6);
    queue.select(3);
    queue.repeat = Repeat::All;
    queue.continue_from(vec![], 6).unwrap();
    assert_eq!(queue.following(false, 0), None);
    queue.continue_from(vec![5, 4], 6).unwrap();
    assert_eq!(queue.current(), 3);
    assert_eq!(queue.following(false, 0), Some(5));
    queue.toggle_shuffle();
    queue.select(4);
    queue.toggle_shuffle();
    assert_eq!(queue.tracks(), [5, 4]);
    assert_eq!(queue.following(false, 0), Some(5));
}

fn wait_until(session: &mut Session, ready: impl Fn(&Session) -> bool) {
    let start = Instant::now();
    loop {
        session.apply(Command::Poll).unwrap();
        if ready(session) {
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(4), "{:?}", session.state());
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и тестовая ALSA"]
fn widget_follows_queue_and_rejects_stale_taps() -> Result<()> {
    use Command::*;
    let _device = crate::tests::fake_device()?;
    let path = std::env::var_os("PERELIV_TEST_TRACKS").expect("папка стенда");
    let mut session = Session::open(Path::new(&path))?;
    let rows = |s: &Session| -> Result<Vec<serde_json::Value>> {
        Ok(serde_json::from_str(&s.queue.widget_rows(s.tracks())?)?)
    };
    let shown = rows(&session)?;
    assert_eq!(shown.len(), 6);
    let at = shown[5][0].as_u64().unwrap() as usize;
    let key = shown[5][1].as_i64().unwrap();
    assert_eq!(shown[5][2], session.tracks()[5].title.as_ref());
    let paused = session.apply(Move { from: at, to: 1 })?;
    assert!(session.apply(PlayWidget { at, key }).is_err());
    assert_eq!(session.state(), paused);
    assert_eq!(rows(&session)?[1][1], key);
    assert_eq!(session.apply(PlayWidget { at: 1, key })?.index, 5);
    session.apply(Pause)?;
    assert_eq!(rows(&session)?[0][0], 1);
    session.apply(PlayQueued(session.queue().len() - 1))?;
    assert_eq!(rows(&session)?.len(), 1);
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и тестовая ALSA"]
fn rapid_controls_during_blend_keep_position_and_queue() -> Result<()> {
    use Command::*;
    let _device = fake_device()?;
    let path = std::env::var_os("PERELIV_TEST_TRACKS").expect("папка стенда");
    let mut session = Session::open(Path::new(&path))?;
    session.apply(Blend(2_000))?;
    session.apply(BackAfter(0))?;
    let track = session.apply(Select(0))?;
    session.apply(Seek(track.duration_ms - 1_000))?;
    wait_until(&mut session, |s| s.state().index == 1);
    for _ in 0..4 {
        assert_eq!(session.apply(Next)?.index, 2);
        assert_eq!(session.apply(Previous)?.index, 1);
        session.apply(Pause)?;
        session.apply(Seek(3_000))?;
        session.apply(Seek(5_000))?;
        std::thread::sleep(Duration::from_millis(60));
        let held = session.apply(Poll)?;
        assert!(!held.playing);
        assert_eq!((held.index, held.position_ms), (1, 5_000));
        assert_eq!(session.next.map(|(_, i)| i), Some(2));
        session.apply(Play)?;
        wait_until(&mut session, |s| s.position_ms > 5_000);
        assert_eq!(session.state().index, 1);
    }
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и тестовая ALSA с отдельным FAKE_DEV во временной папке"]
fn playback_with_test_tracks() -> Result<()> {
    use Command::*;
    let _device = crate::tests::fake_device()?;
    let path = std::env::var_os("PERELIV_TEST_TRACKS").expect("папка стенда");
    let mut session = Session::open(Path::new(&path))?;
    session.apply(Select(0))?;
    wait_until(&mut session, |s| s.position_ms > 0);
    session.apply(Pause)?;
    let paused = session.apply(Seek(12_000))?;
    let id = session.id;
    let prepared = session.next;
    assert_eq!(session.continue_from(vec![0, 1, 2])?, paused);
    assert_eq!(session.next, prepared);
    assert_eq!(session.apply(Move { from: 2, to: 1 })?, paused);
    assert_eq!(session.id, id);
    assert_eq!(session.next.unwrap().1, 2);
    assert!(session.apply(Select(999)).is_err());
    assert_eq!(session.state(), paused);
    session.apply(Play)?;
    session.apply(Seek(paused.duration_ms - 1500))?;
    wait_until(&mut session, |s| s.state().index == 2);
    assert_eq!(session.next.unwrap().1, 1);
    assert!(session.position_ms < 1500);
    // Конец уходящего трека не должен включать ещё один.
    wait_until(&mut session, |s| s.position_ms > 1700);
    assert_eq!(session.state().index, 2);
    session.apply(Repeat(crate::Repeat::One))?;
    let before = session.id;
    session.apply(Blend(0))?;
    session.apply(Seek(paused.duration_ms - 300))?;
    let seek_id = session.id;
    assert_ne!(before, seek_id);
    wait_until(&mut session, |s| s.id != seek_id);
    assert_eq!(session.state().index, 2);
    assert!(session.playing);
    assert_eq!(session.apply(Next)?.index, 1);
    session.apply(Repeat(crate::Repeat::Off))?;
    session.apply(Seek(paused.duration_ms - 300))?;
    wait_until(&mut session, |s| !s.playing);
    assert_eq!(session.position_ms, 0);
    assert_eq!(session.apply(Play)?.index, 1);
    session.apply(Seek(5200))?;
    assert_eq!(session.apply(Previous)?.index, 1);
    assert_eq!(session.apply(Previous)?.index, 2);
    session.apply(Pause)?;
    session.apply(Seek(12_345))?;
    let before_reset = session.id;
    std::fs::write(&_device.path, "up 44100\n")?;
    session.player.break_output(true);
    wait_until(&mut session, |s| s.id != before_reset);
    assert_eq!(session.player.rate(), 44_100);
    assert!(!session.playing);
    assert_eq!(session.position_ms, 12_345);
    assert_eq!(session.next.unwrap().1, 1);

    // Имитируем исчезнувший файл, меняя лишь путь в памяти стенда.
    session.tracks[3].path = Path::new(&path).join("missing.flac");
    let state = session.continue_from(vec![2, 3, 0])?;
    assert_eq!(state.skipped, Some(3));
    assert_eq!(session.next.unwrap().1, 0);
    let state = session.apply(Next)?;
    assert_eq!(state.skipped, Some(3));
    assert_eq!(state.index, 0);
    session.continue_from(vec![0, 1])?;
    assert!(session.next.is_some());
    session.continue_from(vec![0, 3])?;
    assert!(session.next.is_none());
    assert!(session.apply(Next).is_err());
    assert_eq!(session.state().index, 0);
    Ok(())
}

#[test]
#[ignore = "Нужна изолированная тестовая ALSA"]
fn short_tracks_skip_unreadable_successor_between_polls() -> Result<()> {
    use std::fs;
    let _device = fake_device()?;
    let dir = std::env::temp_dir().join("short-queue");
    fs::create_dir(&dir)?;
    for (name, frames) in [("a", 960), ("b", 960), ("c", 960), ("d", 96_000)] {
        pereliv_engine::wav::write_wav(&dir.join(format!("{name}.wav")), 48_000, &vec![0.; frames * 2]);
    }
    let mut session = Session::open(&dir)?;
    session.apply(Command::Blend(0))?;
    assert_eq!(session.tracks[2].path, dir.join("c.wav"));
    fs::write(dir.join("c.wav"), b"bad")?;
    session.apply(Command::Play)?;
    assert_eq!(session.next.unwrap().1, 1);
    // Не опрашиваем сессию до завершения обоих коротких треков.
    let second = session.player.take_played().unwrap();
    let started = Instant::now();
    while second.millis() < 20 || session.player.now().is_some() {
        assert!(started.elapsed() < Duration::from_secs(4));
        std::thread::sleep(Duration::from_millis(10));
    }
    let state = session.apply(Command::Poll)?;
    assert_eq!(state.index, 3, "{state:?}");
    assert_eq!(state.skipped, Some(2));
    assert!(session.playing);
    drop(session);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn audio_focus_keeps_position_and_user_intent() -> Result<()> {
    use std::fs;
    use std::os::unix::fs::MetadataExt;
    use Command::{Focus as Change, Next, Pause, Play, Poll, Seek};
    use Focus::*;
    let _device = crate::tests::fake_device()?;
    let dir = std::env::temp_dir().join("test-focus");
    fs::create_dir(&dir)?;
    fs::write(dir.join("state.json"), r#"{"format":1,"writeGain":false}"#)?;
    let folder = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let mut s = Session::open_profile(&folder, &dir)?;
    s.set_volume(0.5);
    s.apply(Play)?;
    wait_until(&mut s, |s| s.position_ms > 0);
    let prepared = (s.id, s.next);
    let file = fs::File::open(dir.join("state.json"))?;
    for focus in [Duck, Duck, Full, Duck] {
        assert!(s.apply(Change(focus))?.playing);
        assert_eq!(s.output_volume(), if focus == Duck { 0.15 } else { 0.5 });
    }
    assert_eq!(fs::metadata(dir.join("state.json"))?.ino(), file.metadata()?.ino());
    s.set_volume(0.);
    assert_eq!(s.output_volume(), 0.);
    s.set_volume(0.25);
    assert_eq!(s.output_volume(), 0.075);
    assert!(s.apply(Change(Hold))?.held);
    assert!(s.apply(Change(Duck))?.held);
    assert_eq!(prepared, (s.id, s.next));
    s.apply(Seek(12_345))?;
    std::thread::sleep(Duration::from_millis(180));
    assert_eq!(s.apply(Poll)?.position_ms, 12_345);
    assert!(!s.apply(Change(Full))?.held);
    assert_eq!(s.output_volume(), 0.25);
    wait_until(&mut s, |s| s.position_ms > 12_345);
    s.apply(Change(Hold))?;
    assert!(s.apply(Next)?.held);
    let paused = s.apply(Pause)?;
    assert!(!paused.playing && !paused.held);
    assert_eq!(s.apply(Change(Full))?, paused);
    s.apply(Play)?;
    s.apply(Change(Duck))?;
    s.apply(Pause)?;
    assert_eq!(s.output_volume(), 0.25);
    assert!(!s.apply(Change(Full))?.playing);
    drop(s);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn saved_playlist_survives_restart() -> Result<()> {
    use serde_json::{Value, json};
    use std::fs;
    use Command::*;
    let _device = crate::tests::fake_device()?;
    let folder = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join("test-playlist");
    fs::create_dir(&dir)?;
    let paths = (0..4).map(|id| folder.join(format!("{id:02}.flac"))).collect::<Vec<_>>();
    fs::write(dir.join("lists.json"), json!({
        "playlists": [
            {"name": "А", "paths": [paths[0], "offline", paths[1], paths[2]], "cover":"a.jpg"},
            {"name": "Б", "paths": [paths[3], paths[1]]}
        ],
        "own": [{"path":paths[3]}, {"path":paths[2]}, {"path":paths[1]}, {"path":paths[0]}],
        "favorites": [paths[2], paths[1]], "future": {"nested":true}
    }).to_string())?;
    fs::write(dir.join("state.json"), json!({
        "format": 1, "order":"own", "path":paths[0], "source":"Плейлист «А»",
        "seconds":12.345, "playing":true, "netOn":false, "future":[42], "writeGain":false
    }).to_string())?;
    let open = || Session::open_profile(&folder, &dir);
    let mut session = open()?;
    assert!(open().is_err());
    assert_eq!(session.source(), Source::List(1));
    assert_eq!(session.queue(), [3, 2, 1]);
    assert_eq!(session.position_ms, 12345);
    assert!(!session.playing);
    session.apply(Play)?;
    wait_until(&mut session, |s| s.position_ms > 12345);
    let id = session.id;
    let prepared = session.next.unwrap();
    assert_eq!(prepared.1, 2);
    session.apply(MoveInList { list: 2, from: 0, to: 1 })?;
    assert_eq!(session.next, Some(prepared));
    assert_eq!(session.queue(), [3, 2, 1]);
    session.apply(MoveInList { list: 1, from: 2, to: 1 })?;
    assert_eq!(session.id, id);
    assert_eq!(session.queue(), [3, 1, 2]);
    assert_eq!(session.next.unwrap().1, 1);
    let duration = session.state().duration_ms;
    session.apply(Seek(duration - 1000))?;
    wait_until(&mut session, |s| s.state().index == 1);
    session.apply(Pause)?;
    let paused = session.apply(Seek(6789))?;
    drop(session);
    let mut session = open()?;
    assert_eq!(session.state(), paused);
    assert_eq!(session.source(), Source::List(1));
    assert_eq!(session.queue(), [3, 1, 2]);
    assert_eq!(session.playlists()[2].tracks(), [2, 0]);
    #[cfg(target_os = "linux")]
    {
        let stream = session.id;
        assert_eq!(session.apply(UseLibrary)?, paused);
        assert_eq!(session.source(), Source::Library);
        assert_eq!(session.queue(), (0..session.tracks().len()).collect::<Vec<_>>());
        assert_eq!(session.apply(UseList(2))?, paused);
        assert_eq!(session.queue(), [1, 2, 0]);
        assert_eq!(session.apply(UseList(1))?, paused);
        assert_eq!(session.id, stream);
        assert_eq!(session.queue(), [3, 1, 2]);
    }
    let read = |file: &str| -> Value {
        serde_json::from_slice(&fs::read(dir.join(file)).unwrap()).unwrap()
    };
    let lists = read("lists.json");
    assert_eq!(lists["playlists"][0]["paths"][1], "offline");
    assert_eq!(lists["playlists"][0]["cover"], "a.jpg");
    assert_eq!(lists["future"]["nested"], true);
    assert_eq!(read("state.json")["future"], json!([42]));
    assert_eq!(read("state.json")["netOn"], false);
    session.apply(ToggleShuffle)?;
    let mixed = session.queue().to_vec();
    let slot = read("state.json")["queueSlot"].as_u64().unwrap();
    let snapshot = dir.join(format!("queue-{slot}.json"));
    let unchanged = fs::metadata(&snapshot)?.modified()?;
    let revision = session.queue.revision;
    session.apply(Seek(9123))?;
    session.apply(Pause)?;
    assert_eq!(session.queue.revision, revision);
    assert_eq!(read("state.json")["queueSlot"], slot);
    assert_eq!(fs::metadata(&snapshot)?.modified()?, unchanged);
    assert!(!dir.join(format!("queue-{}.json", 1 - slot)).exists());
    session.apply(MoveInList { list: 1, from: 1, to: 0 })?;
    assert_eq!(session.queue(), mixed);
    drop(session);
    let mut session = open()?;
    assert_eq!(session.queue(), mixed);
    assert_eq!(session.position_ms, 9123);
    session.apply(ToggleShuffle)?;
    assert_eq!(session.queue(), [1, 3, 2]);
    session.apply(PlayNext(0))?;
    session.save_playlist("Очередь 1")?;
    assert!(session.save_playlist("Очередь 1").is_err());
    drop(session);
    let mut session = open()?;
    assert_eq!(session.source(), Source::Manual);
    assert_eq!(session.queue(), [1, 0, 3, 2]);
    assert_eq!(session.playlists()[3].tracks(), session.queue());
    session.apply(UseList(2))?;
    assert_eq!(session.queue(), [1, 2, 0]);
    drop(session);
    let mut session = open()?;
    assert_eq!(session.queue(), [1, 2, 0]);
    assert_eq!(session.apply(Next)?.index, 2);
    assert_eq!(session.queue(), [2, 0]);
    session.apply(PlayList { list: 0, at: 1 })?;
    assert_eq!(session.source(), Source::List(0));
    session.apply(Pause)?;
    drop(session);
    fs::rename(dir.join("state.json"), dir.join("state.json.good"))?;
    fs::write(dir.join("state.json"), b"{")?;
    let mut session = open()?;
    assert_eq!(session.source(), Source::List(0));
    assert_eq!(session.state().index, 2);
    session.save()?;
    assert_eq!(fs::read(dir.join("state.json.broken"))?, b"{");
    drop(session);
    fs::remove_dir_all(&dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn sorted_and_detached_lists_keep_the_visible_queue_on_restart() -> Result<()> {
    use serde_json::json;
    use std::fs;
    let _device = fake_device()?;
    let folder = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join(format!("active-list-{}", fastrand::u64(..)));
    fs::create_dir(&dir)?;
    let path = |id| folder.join(format!("{id:02}.flac"));
    profile::save(&dir, "state.json", &json!({"writeGain":false, "listOrder":"title",
        "source":"Плейлист «А»", "path":path(0)}))?;
    profile::save(&dir, "lists.json", &json!({"favorites":[path(2),path(0)],
        "playlists":[{"name":"А","paths":[path(0),path(3),path(1)]}]}))?;
    let open = || Session::open_profile(&folder, &dir);
    let mut s = open()?;
    assert_eq!(s.list(1)?, [0, 1, 3]);
    assert_eq!(s.queue(), s.list(1)?);
    assert_eq!(s.apply(Command::PlayList { list: 1, at: 1 })?.index, 1);
    s.apply(Command::Pause)?;
    s.apply(Command::Seek(2222))?;
    s.collection("delete", 1, 0, "", &[])?;
    s.apply(Command::Poll)?;
    drop(s);
    let mut s = open()?;
    assert_eq!(s.source(), Source::Manual);
    assert_eq!(s.queue(), [0, 1, 3]);
    assert_eq!((s.state().index, s.position_ms), (1, 2222));
    s.collection("sort", 0, 0, "own", &[])?;
    s.apply(Command::PlayList { list: 0, at: 0 })?;
    s.apply(Command::Pause)?;
    s.apply(Command::ToggleShuffle)?;
    s.collection("clear", 8, 0, "", &[])?;
    s.apply(Command::Poll)?;
    drop(s);
    let mut s = open()?;
    assert_eq!(s.source(), Source::Manual);
    assert!(s.queue.shuffled());
    s.apply(Command::ToggleShuffle)?;
    assert_eq!(s.queue(), [2, 0]);
    drop(s);
    fs::remove_dir_all(dir)
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS с тестовыми файлами тишины"]
fn library_cache_and_unique_relink() -> Result<()> {
    use serde_json::{Value, json};
    use std::fs;
    use std::os::unix::fs::MetadataExt;
    let input = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join("test-cache");
    fs::create_dir(&dir)?;
    let folder = dir.join("music");
    fs::create_dir(&folder)?;
    let old = folder.join("before.flac");
    let new = folder.join("after.flac");
    fs::copy(input.join("00.flac"), folder.join("other.flac"))?;
    fs::copy(input.join("01.flac"), &old)?;
    let cache = dir.join("library.json");
    let load = || load_profile(&dir, &folder);
    let (mut data, tracks) = load()?;
    let inode = fs::metadata(&cache)?.ino();
    assert_eq!(tracks.len(), 2);
    data.create("Список", &tracks, &[1, 0])?;
    drop(data);
    let (mut data, mut tracks) = load()?;
    assert_eq!(fs::metadata(&cache)?.ino(), inode);
    let mut queue = Queue::library(2);
    data.restore(&folder, &mut tracks, &mut queue)?;
    queue.start_list(vec![1, 0], 1);
    data.save_state(&tracks, &queue, Source::List(1), 4250, false)?;
    drop(data);
    let mut rows: Value = serde_json::from_slice(&fs::read(&cache)?)?;
    for row in rows.as_array_mut().unwrap() {
        row["extra"] = json!(17);
    }
    fs::write(&cache, rows.to_string())?;
    fs::rename(&old, &new)?;
    let (mut data, mut tracks) = load()?;
    let mut queue = Queue::library(2);
    assert_eq!(data.restore(&folder, &mut tracks, &mut queue)?, (Source::List(1), 4250));
    assert_eq!(tracks[queue.current()].path, new);
    assert_eq!(data.playlists[1].tracks(), [1, 0]);
    let rows: Vec<Value> = serde_json::from_slice(&fs::read(&cache)?)?;
    assert_eq!(rows.len(), 3);
    let missing = rows.iter().find(|row| row["path"] == json!(old)).unwrap();
    assert_eq!(missing["away"], true);
    assert_eq!(missing["extra"], 17);
    drop(data);
    fs::copy(&new, folder.join("duplicate.flac"))?;
    let (mut data, mut tracks) = load()?;
    let mut queue = Queue::library(tracks.len());
    assert_eq!(data.restore(&folder, &mut tracks, &mut queue)?, (Source::List(1), 0));
    assert_eq!(data.playlists[1].tracks(), [0]);
    drop(data);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS с тестовыми файлами тишины"]
fn refreshing_a_broken_row_keeps_the_other_file_stamps() -> Result<()> {
    use std::fs;
    let input = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join("test-cache-stamps");
    fs::create_dir(&dir)?;
    let folder = dir.join("music");
    fs::create_dir(&folder)?;
    for name in ["00.flac", "01.flac", "02.flac"] {
        fs::copy(input.join(name), folder.join(name))?;
    }
    let load = || load_profile(&dir, &folder).map(|(_, tracks)| tracks);
    assert_eq!(load()?.len(), 3);
    let broken = folder.join("01.flac");
    fs::write(&broken, b"broken")?;
    let tracks = load()?;
    assert_eq!(tracks.len(), 2);
    assert!(tracks.iter().all(|track| track.path != broken && track.stamp.matches(&track.path)));
    fs::copy(input.join("01.flac"), &broken)?;
    assert_eq!(load()?.len(), 3);
    fs::remove_dir_all(dir)
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn external_track_keeps_its_path_and_position() -> Result<()> {
    use Command::*;
    use serde_json::{Value, json};
    use std::fs;
    let _device = crate::tests::fake_device()?;
    let input = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join("test-external");
    let folder = dir.join("music");
    fs::create_dir(&dir)?;
    fs::create_dir(&folder)?;
    let outside = dir.join("вне.flac");
    let local = folder.join("same.flac");
    fs::copy(input.join("00.flac"), &outside)?;
    fs::copy(&outside, &local)?;
    let (data, tracks) = load_profile(&dir, &folder)?;
    let tags = tracks[0].tags().unwrap();
    drop(data);
    fs::write(dir.join("state.json"), json!({
        "format":1, "path":outside, "tags":tags, "seconds":12.345, "repeat":"one", "playing":true
    }).to_string())?;
    let open = || Session::open_profile(&folder, &dir);
    let mut session = open()?;
    assert_eq!(session.library().len(), 1);
    assert_eq!(session.queue(), [0, 1]);
    assert_eq!(session.source(), Source::Manual);
    let state = session.state();
    assert!(!state.playing);
    assert_eq!(state.position_ms, 12345);
    assert_eq!(session.tracks[state.index].path, outside);
    session.apply(Play)?;
    session.apply(Pause)?;
    assert_eq!(session.next.unwrap().1, 1);
    let id = session.id;
    fs::copy(input.join("01.flac"), folder.join("new.flac"))?;
    session.refresh()?.unwrap();
    assert_eq!(session.id, id);
    assert_eq!(session.queue(), [0, 2]);
    assert_eq!(session.next.unwrap().1, 2);
    assert_eq!(session.tracks[2].path, outside);
    session.apply(Seek(6789))?;
    session.apply(ToggleShuffle)?;
    let mixed = session.queue().to_vec();
    drop(session);
    let mut session = open()?;
    assert_eq!(session.queue(), mixed);
    assert_eq!(session.position_ms, 6789);
    session.apply(ToggleShuffle)?;
    session.apply(PlayQueued(0))?;
    session.apply(Pause)?;
    drop(session);
    let mut session = open()?;
    assert_eq!(session.queue(), [0, 2]);
    assert_eq!(session.tracks[2].path, outside);
    assert!(!session.tracks[2].measured);
    let rows: Vec<Value> = serde_json::from_slice(&fs::read(dir.join("library.json"))?)?;
    assert!(rows.iter().all(|row| row["path"] != json!(outside)));
    session.apply(PlayQueued(1))?;
    session.apply(Pause)?;
    drop(session);
    fs::rename(&folder, dir.join("backup"))?;
    fs::create_dir(&folder)?;
    let session = open()?;
    assert!(session.library().is_empty());
    assert_eq!(session.queue(), [0]);
    assert_eq!(session.tracks[0].path, outside);
    drop(session);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn reread_only_changes_edited_tags_at_same_stamp() -> Result<()> {
    use std::{fs, os::unix::fs::MetadataExt};
    let _device = crate::tests::fake_device()?;
    let samples = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join("test-reread");
    let folder = dir.join("music");
    fs::create_dir_all(&folder)?;
    for name in ["00.flac", "01.flac"] { fs::copy(samples.join(name), folder.join(name))?; }
    fs::write(dir.join("state.json"), r#"{"writeGain":false,"slider":0}"#)?;
    let open = || Session::open_profile(&folder, &dir);
    let mut s = open()?;
    wait_until(&mut s, |s| s.sweep.is_none());
    s.apply(Command::Select(0))?;
    s.apply(Command::Pause)?;
    s.apply(Command::Seek(12_345))?;
    let before = s.library()[0].clone();
    assert!(before.measured);
    let inode = || fs::metadata(dir.join("library.json")).unwrap().ino();
    let cache = inode();
    let reread = || Changes { reread: true, ..Default::default() };
    let decks = (s.id, s.next, s.queue.revision);
    assert!(s.refresh_files(reread())?.is_none());
    assert_eq!(decks, (s.id, s.next, s.queue.revision));
    assert_eq!(cache, inode());

    let mut bytes = fs::read(&before.path)?;
    let title = before.title.as_bytes();
    let last = bytes.windows(title.len()).position(|w| w == title).unwrap() + title.len() - 1;
    bytes[last] = b'9';
    let write = |bytes: &[u8]| -> Result<()> {
        fs::write(&before.path, bytes)?;
        fs::File::open(&before.path)?.set_modified(before.stamp.modified)?;
        assert!(before.stamp.matches(&before.path));
        Ok(())
    };
    write(&bytes)?;
    assert!(s.refresh()?.is_none());
    assert_eq!(cache, inode());
    assert_eq!(s.refresh_files(reread())?.unwrap(), [None, Some(1)]);
    assert_ne!(cache, inode());
    let t = &s.library()[0];
    assert_eq!(t.title.as_ref(), "Запись номер 09");
    assert_eq!((t.added, t.measured, t.gain_db), (before.added, true, before.gain_db));
    assert_eq!((s.id, s.next, s.position_ms), (decks.0, decks.1, 12_345));
    write(&vec![0; bytes.len()])?;
    assert!(s.refresh_files(reread())?.is_none());
    assert_eq!(s.read_errors().len(), 1);
    assert_eq!(s.library().len(), 2);
    write(&bytes)?;
    assert!(s.refresh_files(reread())?.is_none());
    assert!(s.read_errors().is_empty());
    s.save()?;
    drop(s);
    let s = open()?;
    assert_eq!(s.library()[0].title.as_ref(), "Запись номер 09");
    assert!(s.library()[0].measured && !s.playing && s.position_ms == 12_345);
    drop(s);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn read_errors_follow_rescans_without_blocking_cache() -> Result<()> {
    use std::fs;
    use std::os::unix::fs::MetadataExt;
    use serde_json::Value;
    let _device = crate::tests::fake_device()?;
    let input = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join("test-errors");
    let folder = dir.join("music");
    fs::create_dir(&dir)?;
    fs::create_dir(&folder)?;
    let broken = folder.join("broken.flac");
    let cache = dir.join("library.json");
    let open = || Session::open_profile(&folder, &dir);
    fs::write(&broken, b"broken")?;
    assert!(open().err().unwrap().to_string().contains("broken.flac"));
    let local = folder.join("local.flac");
    fs::copy(input.join("00.flac"), &local)?;
    fs::create_dir(folder.join(".Trash"))?;
    fs::write(folder.join(".Trash/x.wv"), b"")?;
    for name in ["a.APE", "b.Wv", "c.wma", "notes.txt"] {
        fs::write(folder.join(name), b"")?;
    }
    let mut session = open()?;
    assert_eq!(session.library().len(), 1);
    assert_eq!(session.read_errors().len(), 4);
    assert!(session.read_errors()[0].contains("APE"));
    wait_until(&mut session, |s| s.sweep.is_none());
    let inode = fs::metadata(&cache)?.ino();
    let revision = session.queue.revision;
    assert!(session.refresh()?.is_none());
    assert_eq!(session.queue.revision, revision);
    assert_eq!(fs::metadata(&cache)?.ino(), inode);
    fs::copy(input.join("01.flac"), &broken)?;
    session.refresh()?.unwrap();
    assert_eq!(session.library().len(), 2);
    assert_eq!(session.read_errors().len(), 3);
    fs::write(&broken, b"broken again")?;
    session.refresh()?.unwrap();
    assert_eq!(session.library().len(), 1);
    let rows: Vec<Value> = serde_json::from_slice(&fs::read(&cache)?)?;
    assert!(rows.iter().any(|row| row["away"] == true && row["path"] == broken.to_str().unwrap()));
    drop(session);
    let mut session = open()?;
    assert_eq!(session.read_errors().len(), 4);
    fs::remove_file(&broken)?;
    for name in ["a.APE", "b.Wv", "c.wma"] {
        fs::remove_file(folder.join(name))?;
    }
    assert!(session.refresh()?.is_none());
    assert!(session.read_errors().is_empty());
    drop(session);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn refresh_during_playback_and_pause() -> Result<()> {
    use Command::*;
    use std::fs;
    use std::os::unix::fs::MetadataExt;
    let _device = crate::tests::fake_device()?;
    let input = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join("test-live");
    let folder = dir.join("music");
    fs::create_dir(&dir)?;
    fs::create_dir(&folder)?;
    let path = |id| folder.join(format!("{id:02}.flac"));
    let add = |id| fs::copy(input.join(format!("{id:02}.flac")), path(id));
    for id in 1..=4 {
        add(id)?;
    }
    let open = || Session::open_profile(&folder, &dir);
    let mut session = open()?;
    session.apply(Select(1))?;
    wait_until(&mut session, |s| s.position_ms > 200);
    let id = session.id;
    let next = session.next.unwrap().0;
    let revision = session.queue.revision;
    let cache = dir.join("library.json");
    let inode = fs::metadata(&cache)?.ino();
    assert!(session.refresh()?.is_none());
    assert_eq!(fs::metadata(&cache)?.ino(), inode);
    assert_eq!(session.queue.revision, revision);

    add(0)?;
    assert_eq!(session.refresh()?.unwrap(), [None, Some(0), Some(1), Some(2), Some(3)]);
    assert_eq!(session.queue(), [0, 1, 2, 3, 4]);
    assert_eq!(session.state().index, 2);
    assert!(session.playing && session.position_ms >= 200);
    assert_eq!(session.id, id);
    assert_eq!(session.next, Some((next, 3)));
    session.save_playlist("Проверка")?;
    session.apply(UseList(1))?;
    session.apply(Pause)?;
    session.apply(Seek(12_345))?;
    let id = session.id;
    let renamed = folder.join("sub/renamed.flac");
    fs::create_dir(folder.join("sub"))?;
    fs::rename(path(2), &renamed)?;
    fs::rename(path(3), dir.join("hidden"))?;
    session.refresh()?.unwrap();
    let state = session.apply(Poll)?;
    assert_eq!(session.id, id);
    assert_eq!(session.tracks[state.index].path, renamed);
    assert_eq!(state.position_ms, 12_345);
    assert_eq!(session.queue(), [0, 1, 2, 3]);
    assert_eq!(session.playlists()[1].tracks(), session.queue());
    assert_eq!(session.tracks[session.next.unwrap().1].path, path(4));
    assert_ne!(session.next.unwrap().0, next);
    drop(session);
    let mut session = open()?;
    assert_eq!(session.state(), state);
    assert_eq!(session.source(), Source::List(1));
    fs::rename(dir.join("hidden"), path(3))?;
    session.refresh()?.unwrap();
    assert_eq!(session.queue(), [0, 1, 2, 3, 4]);
    session.apply(Play)?;
    wait_until(&mut session, |s| s.position_ms > 12345);
    let id = session.id;
    session.apply(Repeat(crate::Repeat::One))?;
    fs::rename(&renamed, dir.join("current"))?;
    session.refresh()?.unwrap();
    assert_eq!(session.library().len(), 4);
    assert_eq!(session.id, id);
    assert_eq!(session.queue(), [0, 1, 4, 2, 3]);
    assert_eq!(session.tracks[session.next.unwrap().1].path, path(3));
    assert!(session.refresh()?.is_none());
    assert_eq!(session.apply(Next)?.index, 2);
    assert_eq!(session.queue(), [0, 1, 2, 3]);
    session.apply(Repeat(crate::Repeat::Off))?;
    session.apply(Pause)?;
    // Заменили следующий файл, сохранив имя, размер и дату.
    let next = session.next.unwrap().0;
    let mut bytes = fs::read(path(4))?;
    let title = session.tracks[3].title.as_bytes();
    let at = bytes.windows(title.len()).position(|s| s == title).unwrap();
    bytes[at + title.len() - 1] = b'9';
    let replacement = dir.join("replacement");
    fs::write(&replacement, bytes)?;
    fs::File::open(&replacement)?.set_modified(fs::metadata(path(4))?.modified()?)?;
    fs::rename(replacement, path(4))?;
    assert_eq!(session.refresh()?.unwrap()[3], None);
    assert!(session.tracks[3].title.ends_with('9'));
    assert_ne!(session.next.unwrap().0, next);
    session.apply(PlayNext(0))?;
    session.apply(ToggleShuffle)?;
    let order = |s: &Session| s.queue().iter().map(|&i| s.tracks[i].path.clone()).collect::<Vec<_>>();
    let mixed = order(&session);
    add(5)?;
    session.refresh()?.unwrap();
    assert_eq!(order(&session), mixed);
    session.apply(Poll)?;
    drop(session);
    let mut session = open()?;
    assert_eq!(order(&session), mixed);
    session.apply(ToggleShuffle)?;
    assert_eq!(order(&session), [path(1), path(3), path(0), path(4)]);
    fs::rename(&folder, dir.join("unmounted"))?;
    assert!(session.refresh().is_err());
    assert_eq!(order(&session), [path(1), path(3), path(0), path(4)]);
    drop(session);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужна изолированная тестовая ALSA"]
fn listening_counts_crossfade_once_and_ignores_seek() -> Result<()> {
    use Command::*;
    use serde_json::Value;
    use std::fs;
    let _device = crate::tests::fake_device()?;
    let dir = std::env::temp_dir().join("listening-player");
    fs::create_dir(&dir)?;
    for name in ["a.wav", "b.wav"] {
        pereliv_engine::wav::write_wav(&dir.join(name), 48_000, &vec![0.; 57_600 * 2]);
    }
    let totals = |key: &str| -> Result<(u64, u64)> {
        let mut ms = 0;
        let mut plays = 0;
        for entry in fs::read_dir(dir.join("listening"))? {
            let path = entry?.path();
            if path.extension().is_some_and(|ext| ext == "json") {
                let rows: Value = serde_json::from_slice(&fs::read(path)?)?;
                ms += rows[key]["ms"].as_u64().unwrap_or_default();
                plays += rows[key]["plays"].as_u64().unwrap_or_default();
            }
        }
        Ok((ms, plays))
    };
    let mut session = Session::open_profile(&dir, &dir)?;
    session.apply(Blend(300))?;
    session.apply(Play)?;
    wait_until(&mut session, |s| !s.playing);
    assert_eq!(totals("a\0\0")?, (900, 1));
    assert_eq!(totals("b\0\0")?, (1200, 1));
    drop(session);
    let mut session = Session::open_profile(&dir, &dir)?;
    session.apply(Blend(0))?;
    session.apply(Seek(1050))?;
    session.apply(Play)?;
    wait_until(&mut session, |s| !s.playing);
    assert_eq!(totals("b\0\0")?, (1350, 1));
    session.apply(Play)?;
    wait_until(&mut session, |s| s.position_ms >= 300);
    session.apply(Pause)?;
    let paused = totals("b\0\0")?;
    std::thread::sleep(Duration::from_millis(100));
    session.apply(Seek(800))?;
    assert_eq!(totals("b\0\0")?, paused);
    session.apply(Play)?;
    wait_until(&mut session, |s| !s.playing);
    assert_eq!(totals("b\0\0")?, (paused.0 + 400, 2));
    session.apply(Repeat(crate::Repeat::One))?;
    session.apply(Play)?;
    let first = session.id;
    wait_until(&mut session, |s| s.id != first);
    let repeated = totals("b\0\0")?;
    assert_eq!(repeated.1, 3);
    wait_until(&mut session, |s| s.position_ms >= 650);
    drop(session);
    let closed = totals("b\0\0")?;
    assert_eq!(closed.1, 4);
    assert!(closed.0 > repeated.0);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужна изолированная тестовая ALSA"]
fn background_gain_survives_restart_and_file_replacement() -> Result<()> {
    use Command::*;
    use pereliv_engine::{loudness, wav::write_wav};
    use serde_json::{Value, json};
    use std::fs;
    use std::os::unix::fs::MetadataExt;
    let _device = crate::tests::fake_device()?;
    let dir = std::env::temp_dir().join("gain-player");
    fs::create_dir(&dir)?;
    let first = dir.join("a.wav");
    let second = dir.join("b.wav");
    let legacy = dir.join("c.wav");
    let cache = dir.join("library.json");
    let read = || -> Result<Vec<Value>> { Ok(serde_json::from_slice(&fs::read(&cache)?)?) };
    let open = || Session::open_profile(&dir, &dir);
    // Уровень синуса −20 LUFS. Во втором файле одиночный пик ограничит усиление.
    let mut samples = Vec::new();
    for frame in 0..96_000 {
        let value = 0.1 * (std::f64::consts::TAU * frame as f64 / 48.).sin() as f32;
        samples.extend([value, value]);
    }
    write_wav(&first, 48_000, &samples);
    samples[48_000] = 1.;
    write_wav(&second, 48_000, &samples);
    write_wav(&legacy, 48_000, &samples);
    let peak = loudness::measure(&second).unwrap();
    assert!(peak.lufs < -18. && peak.gain_db() < 0.);
    assert!((peak.peak_db + peak.gain_db() + 1.).abs() <= 0.051);
    drop(load_profile(&dir, &dir)?);
    let mut rows = read()?;
    for row in &mut rows {
        row["gainDb"] = json!(12.);
        row["future"] = json!(42);
        if row["path"] == json!(legacy) {
            row["ownGainDb"] = json!(-4.5);
            row["seconds"] = Value::Null;
        }
    }
    fs::write(&cache, serde_json::to_vec(&rows)?)?;
    let mut session = open()?;
    // Доставим результаты только после подготовки обеих дорожек.
    let sweep = session.sweep.take().unwrap();
    session.apply(Play)?;
    session.apply(Pause)?;
    let paused = session.apply(Seek(400))?;
    let decks = (session.id, session.next);
    assert_eq!(session.next.unwrap().1, 1);
    assert_eq!((session.gain(0), session.gain(1), session.gain(2)), (0., 0., -4.5));
    session.sweep = Some(sweep);
    wait_until(&mut session, |s| s.sweep.is_none());
    assert_eq!((session.gain(0), session.gain(1)), (2., peak.gain_db()));
    assert_eq!(session.state(), paused);
    session.apply(Leveling(false))?;
    assert_eq!((session.gain(0), session.gain(1)), (0., 0.));
    session.apply(Leveling(true))?;
    assert_eq!(decks, (session.id, session.next));
    assert_eq!((session.gain(0), session.gain(1)), (2., peak.gain_db()));
    assert!(read()?.iter().all(|r| r["future"] == 42 && r["ownGainDb"].is_number()));
    let inode = fs::metadata(&cache)?.ino();
    drop(session);
    let mut session = open()?;
    assert!(session.sweep.is_none());
    assert_eq!(session.state(), paused);
    assert_eq!(session.gain(2), -4.5);
    assert_eq!(fs::metadata(&cache)?.ino(), inode);

    let replace = |path: &Path| -> Result<()> {
        let tmp = dir.join("replacement");
        write_wav(&tmp, 48_000, &vec![0.; samples.len()]);
        fs::File::open(&tmp)?.set_modified(fs::metadata(path)?.modified()?)?;
        fs::rename(tmp, path)
    };
    session.apply(Play)?;
    session.apply(Pause)?;
    let stamp = session.tracks[0].stamp;
    let late = leveling::Update { stamp, gain: 8., write_later: false };
    let stale = std::collections::HashMap::from([(first.clone(), (stamp, late))]);
    replace(&first)?;
    library::save_gains(&dir, &stale)?;
    assert_eq!(fs::metadata(&cache)?.ino(), inode);
    session.refresh()?.unwrap();
    wait_until(&mut session, |s| s.sweep.is_none());
    assert_eq!(session.detached_gain, Some(2.));
    assert_eq!(session.gain(0), 0.);
    session.apply(Seek(500))?;
    assert!(session.detached_gain.is_none());
    drop(session);
    replace(&second)?;
    let mut session = open()?;
    assert!(!session.tracks[1].measured);
    wait_until(&mut session, |s| s.sweep.is_none());
    assert_eq!(session.gain(1), 0.);
    drop(session);

    replace(&second)?;
    fs::write(dir.join("state.json"), r#"{"leveling":false,"writeGain":false}"#)?;
    let mut session = open()?;
    assert!(!session.tracks[1].measured);
    assert!(session.sweep.is_none());
    session.apply(Leveling(true))?;
    wait_until(&mut session, |s| s.sweep.is_none());
    assert!(session.tracks[1].measured);
    assert_eq!(session.gain(1), 0.);
    drop(session);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
fn added_formats_enter_library_and_keep_tags() -> Result<()> {
    use std::{fs, time::SystemTime};
    let dir = std::env::temp_dir().join(format!("formats-{}", fastrand::u64(..)));
    let music = dir.join("music");
    fs::create_dir_all(&music)?;
    fs::write(music.join("track.APE"), include_bytes!("../../engine/tests/data/short16.ape"))?;
    for (ext, codec, mux) in [("WMA", "wmav2", "asf"), ("wv", "wavpack", "wv"),
            ("aac", "aac", "adts"), ("adts", "aac", "adts"), ("mp2", "mp2", "mp2")] {
        assert!(std::process::Command::new("ffmpeg")
            .args(["-v", "error", "-nostdin", "-f", "lavfi", "-i", "sine=frequency=500:duration=1",
                "-threads", "1", "-c:a", codec, "-f", mux])
            // FFmpeg по умолчанию выдаёт 384 кбит/с даже для моно MP2 (недопустимо).
            .args(if ext == "mp2" { &["-b:a", "160k"][..] } else { &[] })
            .arg(music.join(format!("track.{ext}"))).status()?.success());
    }
    let invalid = dir.join("mono-384.mp2");
    assert!(std::process::Command::new("ffmpeg")
        .args(["-v", "error", "-nostdin", "-f", "lavfi", "-i", "sine=frequency=500:duration=1",
            "-threads", "1", "-c:a", "mp2", "-b:a", "384k", "-f", "mp2"])
        .arg(&invalid).status()?.success());
    assert!(library::outside(&invalid).is_err());
    let mut scan = library::initial(&music)?;
    let tracks = Profile::open(&dir)?.load_tracks(&mut scan)?;
    assert!(scan.issues.is_empty(), "{:?}", scan.issues);
    assert_eq!(tracks.len(), 6);
    for track in &tracks {
        let path = &track.path;
        let editor = track.editor()?;
        editor.write(["Трек", "Группа", "Альбом", "2026", "Рок"], None)?;
        fs::File::open(path)?.set_modified(SystemTime::now() - Duration::from_secs(60))?;
        pereliv_engine::tags::write_track_gain(path, -4.25).map_err(|e| std::io::Error::other(e.to_string()))?;
        let saved = library::outside(path)?;
        assert_eq!(saved.editor()?.fields, ["Трек", "Группа", "Альбом", "2026", "Рок"]);
        assert_eq!(saved.tag_gain_db, Some(-4.25));
    }
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
fn replay_gain_respects_format_support_and_write_setting() -> Result<()> {
    use std::{fs, time::SystemTime};
    let dir = std::env::temp_dir().join(format!("gain-{}", fastrand::u64(..)));
    fs::create_dir(&dir)?;
    let zvell = dir.join("tag.ZvElL");
    fs::write(&zvell, include_bytes!("../../engine/tests/data/replaygain.zvell"))?;
    let caf = dir.join("silence.caf");
    assert!(std::process::Command::new("ffmpeg")
        .args(["-v", "error", "-nostdin", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=0.5",
            "-threads", "1", "-c:a", "pcm_s16le"])
        .arg(&caf).status()?.success());
    let old = SystemTime::now() - Duration::from_secs(60);
    for (path, write) in [(&zvell, false), (&caf, true)] {
        fs::File::open(path)?.set_modified(old)?;
        let track = library::outside(path)?;
        let sweep = leveling::Sweep::start(std::slice::from_ref(&track), &Queue::library(1), None, write).unwrap();
        let updates: Vec<_> = sweep.results.iter().collect();
        assert_eq!(updates.len(), 1, "{}", path.display());
        let (index, update) = updates[0];
        assert_eq!((index, update.gain, update.write_later), (0, 0.0, false));
        assert!(update.stamp == track.stamp && track.stamp.matches(path));
    }
    let track = library::outside(&zvell)?;
    assert_eq!(track.tag_gain_db, Some(-4.25));
    let sweep = leveling::Sweep::start(&[track], &Queue::library(1), None, true).unwrap();
    let updates: Vec<_> = sweep.results.iter().collect();
    assert_eq!(updates.len(), 2); // Замер и подтверждение фактической записи.
    assert!(!updates[1].1.write_later && updates[1].1.stamp.matches(&zvell));
    assert_eq!(library::outside(&zvell)?.tag_gain_db, Some(0.0));
    fs::remove_file(caf)?;
    fs::remove_file(zvell)?;
    fs::remove_dir(dir)?;
    Ok(())
}

#[cfg(target_os = "linux")]
#[test]
#[ignore = "Нужна изолированная тестовая ALSA"]
fn replay_gain_respects_tolerance_and_retries_busy_files() -> Result<()> {
    use Command::*;
    use pereliv_engine::{decode::fingerprint, info, tags, wav::write_wav};
    use serde_json::{Value, json};
    use std::fs;
    use std::os::unix::fs::MetadataExt;
    use std::process::Stdio;
    use std::time::SystemTime;
    let _device = crate::tests::fake_device()?;
    let dir = std::env::temp_dir().join("replay-gain");
    fs::create_dir(&dir)?;
    let cache = dir.join("library.json");
    let open = || Session::open_profile(&dir, &dir);
    let read = || -> Result<Vec<Value>> { Ok(serde_json::from_slice(&fs::read(&cache)?)?) };
    let old = SystemTime::now() - Duration::from_secs(60);
    let make = |name: &str, gain: Option<f64>| -> Result<PathBuf> {
        let path = dir.join(name);
        write_wav(&path, 48_000, &vec![0.; 192_000]);
        fs::File::open(&path)?.set_modified(old)?;
        if let Some(db) = gain {
            tags::write_track_gain(&path, db).unwrap();
            fs::File::open(&path)?.set_modified(old)?;
        }
        Ok(path)
    };
    let close = make("a.wav", Some(0.5))?;
    let far = make("b.wav", Some(-0.51))?;
    let busy = make("c.wav", None)?;
    let legacy = make("d.wav", None)?;
    let unchanged = fs::metadata(&close)?.ino();
    let original = fingerprint(&far).unwrap();
    drop(load_profile(&dir, &dir)?);
    let mut rows = read()?;
    let row = rows.iter_mut().find(|r| r["path"] == json!(legacy)).unwrap();
    row["ownGainDb"] = json!(-2.);
    row["writeLater"] = json!(true);
    row["future"] = json!(42);
    fs::write(&cache, serde_json::to_vec(&rows)?)?;
    // У другого процесса открыт дескриптор для записи, сами данные не меняются.
    let mut writer = std::process::Command::new("cat").stdin(Stdio::piped())
        .stdout(fs::OpenOptions::new().append(true).open(&busy)?).spawn()?;
    let mut session = open()?;
    session.apply(Play)?;
    session.apply(Pause)?;
    let decks = (session.id, session.next);
    wait_until(&mut session, |s| s.sweep.is_none());
    assert_eq!(fs::metadata(&close)?.ino(), unchanged);
    assert_eq!(info::read_info(&close).unwrap().gain_db, Some(0.5));
    assert_eq!(info::read_info(&far).unwrap().gain_db, Some(0.));
    assert_eq!(fingerprint(&far).unwrap(), original);
    assert_eq!(info::read_info(&legacy).unwrap().gain_db, Some(-2.));
    assert!(info::read_info(&busy).unwrap().gain_db.is_none());
    let rows = read()?;
    let pending = rows.iter().find(|r| r["path"] == json!(busy)).unwrap();
    assert_eq!(pending["ownGainDb"], 0.);
    assert_eq!(pending["writeLater"], true);
    let inode = fs::metadata(&cache)?.ino();
    assert!(session.refresh()?.is_none());
    wait_until(&mut session, |s| s.sweep.is_none());
    assert_eq!(fs::metadata(&cache)?.ino(), inode);
    assert!(writer.wait()?.success());
    assert!(session.refresh()?.is_none());
    wait_until(&mut session, |s| s.sweep.is_none());
    assert_eq!(info::read_info(&busy).unwrap().gain_db, Some(0.));
    assert_eq!(decks, (session.id, session.next));
    assert!(session.detached_gain.is_none());
    for row in read()? {
        let meta = fs::metadata(row["path"].as_str().unwrap())?;
        assert_eq!(row["size"], meta.len());
        assert_eq!(row["gainFile"][1], meta.ino());
        assert!(row.get("writeLater").is_none());
        if row["path"] == json!(legacy) {
            assert_eq!(row["gainDb"], -2.);
            assert_eq!(row["future"], 42);
        }
    }
    session.apply(WriteGain(false))?;
    drop(session);
    let inode = fs::metadata(&cache)?.ino();
    let mut session = open()?;
    assert!(session.sweep.is_none());
    assert_eq!(fs::metadata(&cache)?.ino(), inode);
    let disabled = make("e.wav", None)?;
    session.refresh()?.unwrap();
    wait_until(&mut session, |s| s.sweep.is_none());
    assert!(session.tracks[4].measured);
    assert!(info::read_info(&disabled).unwrap().gain_db.is_none());
    drop(session);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn folder_art_and_thumbnails_follow_the_album_without_restarting_audio() -> Result<()> {
    use pereliv_engine::{cover, info, tags};
    use std::fs;
    use std::os::unix::fs::{MetadataExt, symlink};
    let _device = crate::tests::fake_device()?;
    let input = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join("test-covers");
    let folder = dir.join("Альбом 00");
    let cache = dir.join("thumbs");
    fs::create_dir(&dir)?;
    fs::create_dir(&folder)?;
    let first = folder.join("00.flac");
    let second = folder.join("01.flac");
    let third = folder.join("02.flac");
    fs::copy(input.join("00.flac"), &first)?;
    fs::copy(input.join("01.flac"), &second)?;
    fs::copy(input.join("02.flac"), &third)?;
    let image = |path: &Path| info::read_cover(path).unwrap().unwrap().0;
    let embedded = image(&first);
    let front = image(&second);
    let other = image(&third);
    // Два файла с одним изображением переиспользуют JPEG, другой размер и картинка — нет.
    let copies = dir.join("copies");
    let copy = dir.join("copy.flac");
    fs::copy(&first, &copy)?;
    let small = library::outside(&first)?.artwork().unwrap().thumbnail(&copies, 56)?;
    let duplicate = library::outside(&copy)?;
    let art = duplicate.artwork().unwrap();
    assert_eq!(art.thumbnail_with(&copies, 56, |_| panic!("duplicate resize"))?, small);
    assert_eq!(art.thumbnail(&copies, 168)?, cover::shrink(&embedded, 168).unwrap());
    assert_eq!(library::outside(&second)?.artwork().unwrap().thumbnail(&copies, 168)?, cover::shrink(&front, 168).unwrap());
    fs::remove_file(copy)?;
    fs::remove_dir_all(copies)?;
    let edit = |path: &Path, album: &str| tags::edit_tags(path, &tags::Edit {
        album: Some(album.into()), cover: Some(None), ..Default::default()
    }).unwrap();
    edit(&second, "альбом 00");
    edit(&third, "");
    fs::write(dir.join("state.json"), r#"{"writeGain":false}"#)?;
    let open = || Session::open_profile(&folder, &dir);
    let mut session = open()?;
    session.apply(Command::Select(0))?;
    session.apply(Command::Pause)?;
    let playing = session.id;
    let prepared = session.next;
    assert!(prepared.is_some());
    let revision = session.queue.revision;
    assert!(session.tracks[1].artwork().is_none());
    fs::write(folder.join("FRONT.JPEG"), &front)?;
    let changed = [Some(0), None, None];
    assert_eq!(session.refresh()?.unwrap(), changed);
    assert_eq!(session.tracks[0].cover()?, embedded);
    assert_eq!(session.tracks[1].cover()?, front);
    assert_eq!(session.tracks[2].cover()?, front);
    // Сняли доступ и выдали снова. Встроенная картинка и очередь не меняются.
    use super::covers::Pictures;
    assert_eq!(Pictures::refresh_albums(&mut session.tracks, false), [1, 2]);
    assert_eq!(session.tracks[0].cover()?, embedded);
    assert!(session.tracks[1].artwork().is_none());
    assert!(session.tracks[2].artwork().is_none());
    fs::write(folder.join("cover.txt"), &other)?;
    assert_eq!(Pictures::refresh_albums(&mut session.tracks, true), [1, 2]);
    assert!(Pictures::refresh_albums(&mut session.tracks, true).is_empty());
    assert_eq!(session.tracks[2].cover()?, front);
    let picture = session.tracks[1].artwork().unwrap();
    let key = picture.key();
    assert_eq!(picture.cached_thumbnail(&cache, 168)?, None);
    assert!(!cache.exists());
    let thumbnail = picture.thumbnail(&cache, 168)?;
    assert_eq!(picture.cached_thumbnail(&cache, 168)?.as_ref(), Some(&thumbnail));
    assert_eq!(picture.cached_thumbnail(&cache, 56)?, None);
    assert_eq!(thumbnail, cover::shrink(&front, 168).unwrap());
    let file = fs::read_dir(&cache)?.next().unwrap()?.path();
    let inode = fs::metadata(&file)?.ino();
    assert_eq!(session.tracks[2].artwork().unwrap().thumbnail(&cache, 168)?, thumbnail);
    assert_eq!(fs::read_dir(&cache)?.count(), 1);
    assert_eq!(fs::metadata(&file)?.ino(), inode);
    fs::write(&file, b"broken")?;
    assert_eq!(picture.cached_thumbnail(&cache, 168)?, None);
    assert_eq!(picture.thumbnail(&cache, 168)?, thumbnail);
    assert_ne!(fs::metadata(&file)?.ino(), inode);
    let folder_art = folder.join("folder.jpg");
    let cover_art = folder.join("CoVeR.jpg");
    fs::write(&folder_art, &other)?;
    assert_eq!(session.refresh()?.unwrap(), changed);
    assert_eq!(session.tracks[1].cover()?, other);
    fs::write(&cover_art, &front)?;
    assert_eq!(session.refresh()?.unwrap(), changed);
    assert_eq!(session.tracks[1].cover()?, front);
    let source = session.tracks[1].artwork().unwrap();
    assert_ne!(source.key(), key);
    let old = source.key();
    assert_eq!(source.thumbnail(&cache, 168)?, thumbnail);
    let replacement = dir.join("replacement.jpg");
    fs::write(&replacement, &other)?;
    fs::rename(replacement, &cover_art)?;
    assert!(Cover::reopen(&cover_art, false, old).is_err());
    assert_eq!(session.refresh()?.unwrap(), changed);
    assert_eq!(session.tracks[1].artwork().unwrap().thumbnail(&cache, 168)?, cover::shrink(&other, 168).unwrap());
    fs::remove_file(&cover_art)?;
    symlink(&first, &cover_art)?;
    assert_eq!(session.refresh()?.unwrap(), changed);
    assert_eq!(session.tracks[1].cover()?, other);
    assert!(session.refresh()?.is_none());
    assert_eq!(session.queue.revision, revision);
    assert_eq!(session.id, playing);
    assert_eq!(session.next, prepared);
    assert!(!session.playing);
    drop(session);
    let mut session = open()?;
    assert_eq!(session.tracks[1].cover()?, other);
    // Один известный альбом плюс файл без альбома, имя папки уже другое.
    edit(&second, "Другой");
    session.refresh()?;
    assert!(session.tracks[2].artwork().is_none());
    assert_eq!(session.tracks[0].cover()?, embedded);
    edit(&first, "Другой");
    session.refresh()?;
    assert!(session.tracks.iter().all(|t| t.artwork().is_none()));
    edit(&third, "Другой");
    session.refresh()?;
    assert!(session.tracks.iter().all(|t| t.cover().unwrap() == other));
    fs::remove_file(&folder_art)?;
    fs::remove_file(folder.join("FRONT.JPEG"))?;
    assert_eq!(session.refresh()?.unwrap(), [None, None, None]);
    assert!(session.tracks.iter().all(|t| t.artwork().is_none()));
    drop(session);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn tag_edits_keep_audio_queue_and_gain() -> Result<()> {
    use Command::*;
    use pereliv_engine::{decode::fingerprint, info};
    use serde_json::{Value, json};
    use std::fs;
    use std::os::unix::fs::{MetadataExt, PermissionsExt};

    let _device = crate::tests::fake_device()?;
    let input = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join("test-editor");
    let folder = dir.join("music");
    fs::create_dir(&dir)?;
    fs::create_dir(&folder)?;
    for file in ["00.flac", "01.flac", "02.flac"] {
        fs::copy(input.join(file), folder.join(file))?;
    }
    fs::write(dir.join("state.json"), r#"{"order":"title","writeGain":false}"#)?;
    let open = || Session::open_profile(&folder, &dir);
    let mut session = open()?;
    wait_until(&mut session, |s| s.sweep.is_none());
    session.save_playlist("Проверка")?;
    session.apply(PlayList { list: 1, at: 0 })?;
    session.apply(Pause)?;
    session.apply(Seek(12_345))?;
    let current = session.id.unwrap();
    let next = session.next.unwrap().0;
    let path = session.tracks[0].path.clone();
    let sound = fingerprint(&path).unwrap();
    let editor = session.tracks[0].editor()?;
    let before = fs::metadata(&path)?.ino();
    assert!(editor.write(editor.fields.each_ref().map(String::as_str), None)?.is_none());
    assert!(editor.write(["a", "", "", "202", ""], None).is_err());
    assert!(Editor::prepare_cover(&b"bad image"[..]).is_err());
    fs::set_permissions(&path, fs::Permissions::from_mode(0o444))?;
    let fields = [" Яяя ", "Группа", "Сборник", "2005", "Инди-рок"];
    assert!(editor.write(fields, None).is_err());
    assert_eq!(before, fs::metadata(&path)?.ino());
    assert_eq!(fs::read(&path)?, fs::read(input.join(path.file_name().unwrap()))?);
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600))?;

    let picture = Editor::prepare_cover(session.tracks[2].cover()?.as_slice())?;
    let change = editor.write(fields, Some(picture.clone()))?.unwrap();
    assert!(editor.write(["Другое", "", "", "", ""], None).is_err());
    let reuse = session.refresh_after(Some(change))?.unwrap();
    let state = session.apply(Poll)?;
    assert!(!state.playing);
    assert_eq!(state.position_ms, 12_345);
    assert_eq!(session.id, Some(current));
    assert_eq!(session.detached_gain, None);
    assert_eq!(session.next, Some((next, session.queue()[1])));
    assert_eq!(session.queue(), session.playlists()[1].tracks());
    let edited = &session.tracks[state.index];
    assert_eq!(reuse[state.index], None);
    assert_ne!(state.index, 0);
    assert_eq!(edited.path, path);
    assert_eq!(edited.title.as_ref(), "Яяя");
    assert_eq!(edited.artist.as_ref(), "Группа");
    assert_eq!(edited.year, Some(2005));
    assert_eq!(edited.editor()?.fields[4], "Инди-рок");
    assert_eq!(edited.cover()?, picture);
    assert!(edited.measured && session.sweep.is_none());
    assert_eq!(fingerprint(&path).unwrap(), sound);
    let read = |file| -> Value { serde_json::from_slice(&fs::read(dir.join(file)).unwrap()).unwrap() };
    assert_eq!(read("lists.json")["tags"][path.to_str().unwrap()], json!(edited.key));
    assert_eq!(read("state.json")["tags"], json!(edited.key));
    let future = session.queue()[1];
    let editor = session.tracks[future].editor()?;
    let change = editor.write(editor.fields.each_ref().map(String::as_str), Some(vec![]))?;
    session.refresh_after(change)?;
    assert_eq!(session.next, Some((next, session.queue()[1])));
    assert!(!session.tracks[session.queue()[1]].editor()?.embedded);
    session.apply(Poll)?;
    drop(session);
    let mut session = open()?;
    assert!(session.sweep.is_none());
    assert_eq!(session.state().position_ms, 12_345);
    let track = &session.tracks[session.state().index];
    assert_eq!(track.path, path);
    assert_eq!(track.cover()?, picture);
    let change = track.editor()?.write(["", "", "", "", ""], Some(vec![]))?;
    session.refresh_after(change)?;
    assert!(session.tracks[session.state().index].tags().is_none());
    let info = info::read_info(&path).unwrap();
    assert_eq!((info.title, info.artist, info.album, info.year, info.has_cover), (None, None, None, None, false));
    assert_eq!(fingerprint(&path).unwrap(), sound);
    assert_eq!(fs::read_dir(&folder)?.count(), 3);
    drop(session);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
fn names_from_tags_are_safe_and_preserve_words() {
    assert_eq!(name_by_tags(" AC/DC ", "03.45: No Sleep."), "AC-DC - 03.45 - No Sleep");
    assert_eq!(name_by_tags("Кто\x1b[31m", "Две\nстроки\r"), "Кто [31m - Две строки");
    assert_eq!(name_by_tags("", "..Тон..."), "Тон");
    assert_eq!(name_by_tags("A", "Why? \"Me\" <a|b> *x*"), "A - Why 'Me' -a-b- x");
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn rename_keeps_links_and_rejects_stale_plans() -> Result<()> {
    use Command::*;
    use serde_json::{Value, json};
    use std::fs;
    use std::os::unix::fs::{MetadataExt, symlink};
    let _device = crate::tests::fake_device()?;
    let input = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join("test-rename");
    let folder = dir.join("music");
    fs::create_dir(&dir)?;
    fs::create_dir(&folder)?;
    let path = |name: &str| folder.join(format!("{name}.flac"));
    for id in ["00", "01", "02", "03", "04"] {
        fs::copy(input.join(format!("{id}.flac")), path(id))?;
    }
    fs::copy(path("00"), path("copy"))?;
    let old = path("00");
    let lists = json!({"favorites":[old], "playlists":[{"name":"Тест","paths":[old,path("01")]}],
        "own":[{"path":old}], "origins":{(old.to_str().unwrap()):"test"}});
    fs::write(dir.join("lists.json"), lists.to_string())?;
    fs::write(dir.join("state.json"), r#"{"order":"own","writeGain":false}"#)?;
    // Эта проверка переносит готовый замер вместе с переименованным файлом.
    drop(load_profile(&dir, &folder)?);
    let cache = dir.join("library.json");
    let mut rows: Vec<Value> = serde_json::from_slice(&fs::read(&cache)?)?;
    for row in &mut rows { row["ownGainDb"] = json!(-4.5); }
    fs::write(cache, serde_json::to_vec(&rows)?)?;
    let open = || Session::open_profile(&folder, &dir);
    let mut s = open()?;
    wait_until(&mut s, |s| s.sweep.is_none());
    s.apply(PlayList { list: 1, at: 0 })?;
    s.apply(Pause)?;
    s.apply(Seek(12_345))?;
    let current = s.id;
    let next = s.next.unwrap().0;
    let rev = s.queue.revision;
    let plan = Rename::plan(s.library());
    assert_eq!(plan.len(), 6);
    assert!(plan.iter().find(|r| r.from == path("copy")).unwrap().blocked.is_some());
    let dest = |file: &str| path(&plan.iter().find(|r| r.from == path(file)).unwrap().stem);
    let new = dest("00");
    let following = dest("01");
    let occupied = dest("02");
    let link = dest("03");
    let stale = dest("04");
    fs::write(&occupied, b"other")?;
    symlink("missing", &link)?;
    fs::write(path("04"), b"changed")?;
    let inode = fs::metadata(&old)?.ino();
    let errors = s.rename(plan)?;
    assert_eq!(errors.len(), 3);
    assert_eq!(fs::read(&occupied)?, b"other");
    assert!(link.is_symlink() && path("03").is_file() && path("02").is_file());
    assert!(!stale.exists() && path("copy").is_file());
    assert_eq!(fs::metadata(&new)?.ino(), inode);
    assert_eq!(s.queue.revision, rev + 1);
    assert_eq!(s.id, current);
    assert_eq!(s.next, Some((next, s.queue()[1])));
    assert_eq!(s.tracks[s.queue()[1]].path, following);
    assert_eq!(s.queue(), s.playlists()[1].tracks());
    assert_eq!(s.playlists()[0].tracks(), [0]);
    assert_eq!(s.tracks[0].path, new);
    assert_eq!(s.tracks[0].gain_db, -4.5);
    assert!(s.tracks[0].measured);
    let editor = s.tracks[0].editor()?;
    let fields = ["Новое", "Café Müller", "", "2026", ""];
    let taken = following.file_stem().unwrap().to_str().unwrap();
    for name in ["", "../escape", ".hidden", "a/b", taken, &"ю".repeat(126)] {
        assert!(s.save_track(&editor, fields, None, name).is_err());
    }
    assert_eq!(fs::metadata(&new)?.ino(), inode);
    s.save_track(&editor, fields, None, "Новое")?;
    assert_eq!(s.id, current);
    assert!(s.detached_gain.is_none());
    assert_eq!(s.next.unwrap().0, next);
    assert_eq!(s.tracks[0].path, path("Новое"));
    assert!(s.tracks[0].measured);
    let editor = s.tracks[0].editor()?;
    s.save_track(&editor, fields, None, "новое")?;
    assert_eq!(s.tracks[0].path, path("новое"));
    let lists: Value = serde_json::from_slice(&fs::read(dir.join("lists.json"))?)?;
    assert_eq!(lists["own"][0]["path"], json!(path("новое")));
    assert_eq!(lists["origins"][path("новое").to_str().unwrap()], "test");
    assert_eq!(lists["tags"][path("новое").to_str().unwrap()], json!(s.tracks[0].key));
    drop(s);
    let mut s = open()?;
    assert_eq!(s.state().position_ms, 12_345);
    assert_eq!(s.tracks[s.state().index].path, path("новое"));
    assert_eq!(s.source(), Source::List(1));
    assert_eq!(s.queue(), s.playlists()[1].tracks());
    assert!(s.tracks[0].measured);
    let extra = s.library().iter().position(|t| t.path == path("copy")).unwrap();
    s.apply(AddToEnd(extra))?;
    s.apply(ToggleShuffle)?;
    let order = s.queue().to_vec();
    let editor = s.tracks[0].editor()?;
    s.save_track(&editor, fields, None, "Финал")?;
    assert_eq!(s.queue(), order);
    drop(s);
    let s = open()?;
    assert_eq!(s.source(), Source::Manual);
    assert_eq!(s.queue(), order);
    assert_eq!(s.tracks[s.state().index].path, path("Финал"));
    assert_eq!(s.state().position_ms, 12_345);
    drop(s);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn staged_edit_relinks_after_process_death() -> Result<()> {
    use std::fs;
    use serde_json::json;
    let _device = crate::tests::fake_device()?;
    let input = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join("test-interrupted");
    let folder = dir.join("music");
    fs::create_dir(&dir)?;
    fs::create_dir(&folder)?;
    let old = folder.join("00.flac");
    let new = folder.join("changed.flac");
    let copy = dir.join("replacement.audio");
    for id in ["00.flac", "01.flac", "02.flac"] { fs::copy(input.join(id), folder.join(id))?; }
    fs::write(dir.join("state.json"), r#"{"writeGain":false}"#)?;
    fs::write(dir.join("lists.json"), json!({"favorites":[old]}).to_string())?;
    let mut s = Session::open_profile(&folder, &dir)?;
    wait_until(&mut s, |s| s.sweep.is_none());
    let id = s.tracks.iter().position(|t| t.path == old).unwrap();
    s.apply(Command::Select(id))?;
    s.apply(Command::Pause)?;
    s.apply(Command::Seek(12345))?;
    s.continue_from(vec![id, (id + 1) % 3])?;
    s.apply(Command::ToggleShuffle)?;
    let editor = s.tracks[id].editor()?;
    drop(s);
    let bytes = fs::read(&old)?;
    let fields = ["Новое", "Тест", "", "2004", "Джаз"];
    let mut edit = editor.write_to(fields, None, Some(&copy))?.unwrap();
    assert_eq!(bytes, fs::read(&old)?);
    assert!(editor.write_to(fields, None, Some(&copy)).is_err());
    fs::copy(&copy, &old)?;
    fs::rename(&old, &new)?;
    edit.after = library::Stamp::from_metadata(&fs::metadata(&new)?)?;
    let changes = Changes { edit: Some(edit), moved: [(old, new.clone())].into(), ..Default::default() };
    let mut s = Session::start(&folder, Some(Profile::open(&dir)?), changes)?;
    s.save()?;
    drop(s);
    let s = Session::open_profile(&folder, &dir)?;
    let t = &s.tracks[s.state().index];
    assert_eq!(t.path, new);
    assert_eq!(&*t.title, "Новое");
    assert!(t.measured);
    assert_eq!(s.source(), Source::Manual);
    assert_eq!(s.queue().len(), 2);
    assert!(s.queue.shuffled());
    assert_eq!(s.state().position_ms, 12345);
    assert_eq!(s.playlists()[0].tracks(), [s.state().index]);
    drop(s);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[cfg(target_os = "linux")]
#[ignore = "Нужны PERELIV_TEST_TRACKS, изолированные ALSA и корзина"]
fn confirmed_removal_keeps_queue_and_never_erases_on_conflict() -> Result<()> {
    use serde_json::{Value, json};
    use std::fs;
    use Command::*;
    assert_eq!(std::env::var("HOME").unwrap(), "/tmp");
    assert!(std::env::var_os("XDG_DATA_HOME").is_none());
    let _device = crate::tests::fake_device()?;
    let input = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join("test-remove");
    let folder = dir.join("music");
    fs::create_dir(&dir)?;
    fs::create_dir(&folder)?;
    let names = ["00.flac", "01.flac", "02.flac"];
    let paths = names.map(|name| folder.join(name));
    for name in names { fs::copy(input.join(name), folder.join(name))?; }
    fs::write(dir.join("state.json"), r#"{"writeGain":false}"#)?;
    fs::write(dir.join("lists.json"), json!({"favorites":paths, "playlists":[{"name":"Играет","paths":paths}],
        "own":[{"path":paths[0]}], "tags":{(paths[0].to_str().unwrap()):"test"}}).to_string())?;
    let mut s = Session::open_profile(&folder, &dir)?;
    s.apply(PlayList { list: 1, at: 0 })?;
    let first = s.tracks[s.state().index].clone();
    s.remove_file(&first, false)?;
    let trash = std::env::temp_dir().join(".local/share/Trash/files/00.flac");
    assert_eq!(fs::read(&trash)?, fs::read(input.join("00.flac"))?);
    assert_eq!(s.library().len(), 2);
    assert_eq!(s.tracks[s.state().index].path, paths[1]);
    assert!(s.state().playing);
    assert_eq!(s.queue(), s.playlists()[1].tracks());
    let lists: Value = serde_json::from_slice(&fs::read(dir.join("lists.json"))?)?;
    assert_eq!(lists["own"], json!([]));
    assert_eq!(lists["tags"], json!({}));
    assert_eq!(lists["favorites"], json!([paths[1], paths[2]]));
    s.apply(Pause)?;
    let second = s.tracks[s.state().index].clone();
    let last = s.tracks[s.queue()[1]].clone();
    fs::rename(&paths[2], folder.join("held"))?;
    fs::copy(input.join("02.flac"), &paths[2])?;
    assert!(s.remove_file(&last, true).is_err());
    assert!(paths[2].is_file());
    s.remove_file(&second, true)?;
    assert!(!paths[1].exists());
    assert!(!s.state().playing);
    assert_eq!(s.position_ms, 0);
    assert_eq!(s.tracks[s.state().index].path, paths[2]);
    drop(s);
    let mut s = Session::open_profile(&folder, &dir)?;
    assert_eq!(s.queue(), [0]);
    let last = s.tracks[0].clone();
    s.remove_file(&last, true)?;
    assert!(s.tracks().is_empty() && s.queue().is_empty());
    assert!(s.apply(Play).is_err());
    assert!(!s.apply(Poll)?.playing);
    fs::rename(&trash, &paths[0])?;
    s.refresh()?;
    assert_eq!(s.library().len(), 1);
    assert!(s.playlists()[0].tracks().is_empty());
    assert_eq!(s.queue(), [0]);
    drop(s);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn collection_order_and_search() -> Result<()> {
    use serde_json::json;
    use std::fs;
    let _device = crate::tests::fake_device()?;
    let folder = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join("collection-test");
    fs::create_dir(&dir)?;
    profile::save(&dir, "state.json", &json!({"writeGain":false, "netOn":false, "slider":0}))?;
    profile::save(&dir, "lists.json", &json!({"favorites":[],"playlists":[{"name":"А","paths":[
        folder.join("02.flac"),"/offline",folder.join("00.flac"),folder.join("01.flac")]}]}))?;
    let open = || Session::open_profile(&folder, &dir);
    let mut s = open()?;
    s.collection("new", -1, 0, "Б", &[])?;
    s.collection("add", 0, 4, "", &[])?;
    s.collection("add", 0, 4, "", &[])?;
    assert_eq!(s.list(0)?, [4]);
    s.collection("add", 1, 3, "", &[])?;
    s.apply(Command::PlayList { list: 1, at: 2 })?;
    let decoder = s.id;
    s.collection("sort", 1, 1, "title", &[])?;
    assert_eq!(s.queue(), [3,2,1,0]);
    assert_eq!(s.next.unwrap().1, 0);
    s.apply(Command::MoveInList {list:1, from:0, to:3})?;
    assert_eq!(s.queue(), [2,1,0,3]);
    s.collection("remove",1,0,"",&[])?;
    assert_eq!(s.next.unwrap().1, 3);
    s.collection("rename",1,0," Один ",&[])?;
    assert!(s.collection("rename",1,0,"Б",&[]).is_err());
    let current = s.tracks[1].path.clone();
    s.collection("sort",-1,1,"artist",&[])?;
    assert_eq!(s.id, decoder);
    assert_eq!(s.tracks[s.state().index].path, current);
    s.collection("move", 0, 3, "", &[])?;
    let own = s.tracks[3].path.clone();
    s.collection("move", 0, 1, "", &[])?;
    s.collection("sort",-1,0,"album",&[])?;
    s.collection("sort",-1,1,"added",&[])?;
    s.collection("sort",-1,0,"own",&[])?;
    assert_eq!(s.tracks[3].path, own);
    assert_eq!(s.queue(), s.list(1)?);
    s.apply(Command::Pause)?;
    drop(s);
    let mut s = open()?;
    assert_eq!(s.source, Source::List(1));
    assert_eq!(s.tracks[s.state().index].path, current);
    assert_eq!(s.tracks[3].path, own);
    assert_eq!(s.playlists()[1].name, "Один");
    assert_eq!(s.queue(), s.list(1)?);
    let saved = profile::read(&dir, "lists.json", json!({}))?;
    assert_eq!(saved["playlists"][0]["paths"][1], "/offline");
    let queue = s.queue().to_vec();
    let jpeg = s.tracks[0].cover()?;
    s.collection("cover",1,0,"",&jpeg)?;
    let copy = s.list_cover(1).unwrap();
    assert_eq!(fs::read(&copy)?, jpeg);
    s.collection("cover",1,0,"",&[])?;
    assert!(!copy.exists());
    s.collection("delete",1,0,"",&[])?;
    assert_eq!(s.source, Source::Manual);
    assert_eq!(s.queue(), queue);
    assert_eq!(s.playlists()[1].name,"Б");
    assert!(s.collection("delete",0,0,"",&[]).is_err());
    s.save()?;
    drop(s);
    let mut s = open()?;
    assert_eq!(s.queue(), queue);
    assert!(s.apply_with_results(Command::Select(2), &[1, 1, 2]).is_err());
    s.apply_with_results(Command::Select(2), &[2, 5, 8])?;
    assert_eq!(s.queue(), [2, 5, 8]);
    s.apply(Command::Next)?;
    assert_eq!(s.state().index, 5);
    s.apply(Command::Pause)?;
    s.tracks[0].key = "Édith\0Ёлка\0Åsa".into();
    assert_eq!(s.search(" елк  asa ediTh "), [0]);
    assert!(s.search("елк нет").is_empty());
    s.stop_sweep();
    s.profile = None;
    s.tracks.resize(100_000, s.tracks[1].clone());
    s.available = s.tracks.len();
    for _ in 0..3 {
        let now = Instant::now();
        assert_eq!(s.search("edith"), [0]);
        eprintln!("Поиск по 100 000 записям: {:?}", now.elapsed());
    }
    drop(s);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
fn journal_is_private_bounded_and_opt_in() -> Result<()> {
    let dir = std::env::temp_dir().join(format!("journal-{}", fastrand::u64(..)));
    let mut profile = Profile::open(&dir)?;
    let path = dir.join("journal/journal.txt");
    profile.note("Трек", true, Some("secret.flac"));
    assert!(!path.exists());
    profile.note("Запуск", false, None);
    profile.journal(1)?;
    profile.note("Трек", true, Some("secret.flac"));
    let short = std::fs::read_to_string(&path)?;
    assert!(short.contains("Трек") && !short.contains("secret"));
    profile.journal(3)?;
    std::fs::write(&path, "Строка\n".repeat(180_000))?;
    profile.note("Трек", true, Some("secret.flac\n"));
    let trimmed = std::fs::read_to_string(&path)?;
    assert!(trimmed.len() < 1_050_000 && trimmed.starts_with("Строка") && trimmed.ends_with("secret.flac\n"));
    drop(profile);
    std::fs::remove_dir_all(dir)
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn selective_clear_and_settings_preserve_playback() -> Result<()> {
    use serde_json::json;
    use std::fs;
    let _device = crate::tests::fake_device()?;
    let input = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join("clear-test");
    let folder = dir.join("Music");
    fs::create_dir_all(&folder)?;
    for name in ["00.flac","01.flac","02.flac"] { fs::copy(input.join(name), folder.join(name))?; }
    profile::save(&dir, "state.json", &json!({"writeGain":false,"netOn":false,"rowHeight":42,
        "unknown":17,"slider":0,"view":"listening","journalNames":true}))?;
    profile::save(&dir,"look.json",&json!({"themes":[{"name":"Sky"}],"shade":"light","width":872}))?;
    let mut s = Session::open_profile(&folder, &dir)?;
    s.collection("new", -1, 0, "А", &[])?;
    s.collection("add", 1, 2, "", &[])?;
    s.collection("add", 1, 0, "", &[])?;
    s.collection("add", 0, 1, "", &[])?;
    s.apply(Command::PlayList {list:1, at:0})?;
    s.apply(Command::Pause)?;
    s.apply(Command::Seek(12345))?;
    let id = s.id;
    s.collection("move",0,2,"",&[])?;
    s.reset_settings()?;
    assert_eq!(s.id, id);
    assert_eq!(s.state().position_ms, 12345);
    let p = s.profile.as_ref().unwrap();
    assert!(p.layout().listening && p.layout().row == 56 && p.state["unknown"] == 17);
    assert!(p.state["journalNames"] != true && s.network()?.online);
    assert_eq!(s.list(1)?.len(),2);
    let look = profile::read(&dir,"look.json",json!({}))?;
    assert!(look["themes"][0]["name"]=="Sky" && look["width"]==872 && look["shade"].is_null());
    s.collection("clear",8,0,"",&[])?;
    assert!(s.list(0)?.is_empty() && s.list(1)?.len()==2);
    s.collection("clear",22,0,"",&[])?;
    assert_eq!(s.queue(),[2,0]);
    assert_eq!(s.id, id);
    assert_eq!(s.source, Source::Manual);
    s.save()?;
    drop(s);
    let s = Session::open_profile(&folder, &dir)?;
    assert_eq!(s.queue(),[2,0]);
    assert_eq!(s.playlists().len(),1);
    assert_eq!(s.state().position_ms,12345);
    assert_eq!(s.library().len(),3);
    drop(s);
    fs::remove_dir_all(dir)?;
    Ok(())
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn mobile_can_open_first_external_file_before_music_is_available() -> Result<()> {
    use std::fs;
    let _device = fake_device()?;
    let input = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap());
    let dir = std::env::temp_dir().join(format!("mobile-first-{}", fastrand::u64(..)));
    let folder = dir.join("Music");
    fs::create_dir(&dir)?;
    let saved = r#"{"path":"missing.flac","seconds":15,"writeGain":false}"#;
    fs::write(dir.join("state.json"), saved)?;
    let open = || Session::start_inner(&folder, Some(Profile::open(&dir)?), Changes::default(), Startup::Mobile);
    {
        let mut s = open()?;
        assert!(s.watch.is_none() && !s.read_errors().is_empty());
        assert!(!s.apply(Command::Poll)?.playing);
    }
    fs::create_dir(&folder)?;
    let mut s = open()?;
    assert!(s.library().is_empty() && s.read_errors().is_empty());
    s.collection("clear", 3, -1, "", &[])?;
    assert!(s.open_files(&[&dir.join("absent.flac")]).is_err());
    assert_eq!(fs::read_to_string(dir.join("state.json"))?, saved);
    s.open_files(&[&input.join("00.flac")])?;
    assert!(s.library().is_empty() && s.state().playing);
    assert_eq!(s.queue(), [0]);
    s.apply(Command::Pause)?;
    drop(s);
    let restored = open()?;
    assert_eq!(restored.tracks()[0].path, input.join("00.flac"));
    drop(restored);
    fs::remove_dir_all(dir)
}

#[test]
#[ignore = "Нужны PERELIV_TEST_TRACKS и изолированная тестовая ALSA"]
fn m3u_round_trip_uses_library_paths_and_keeps_the_queue() -> Result<()> {
    use std::fs;
    let _device = fake_device()?;
    let dir = std::env::temp_dir().join(format!("pereliv-m3u-{}", fastrand::u64(..)));
    let music = dir.join("Музыка");
    let profile = dir.join("profile");
    let lists = dir.join("lists");
    for folder in [&music, &lists, &profile] { fs::create_dir_all(folder)?; }
    let track = PathBuf::from(std::env::var_os("PERELIV_TEST_TRACKS").unwrap()).join("01.flac");
    for name in ["Снег и лёд.flac", "#1.flac", "03.flac"] { fs::copy(&track, music.join(name))?; }
    let open = || Session::open_profile(&music, &profile);
    let mut player = open()?;
    let before = player.queue().to_vec();
    let input = format!("\u{feff}#EXTM3U\r\n#EXTINF:2,Test\r\n../Музыка/Снег и лёд.flac\r\nfile://{}/%231.flac\n/storage/emulated/0/Music/03.flac\n./03.flac\nhttps://example.org/03.flac\nmissing.flac\n", music.display());
    let from = lists.join("Зима.M3U");
    let (result, _) = player.import_file(input.as_bytes(), from.to_str().unwrap())?;
    assert!(result.contains("добавлено 3, пропущено 2, повторов 1"), "{result}");
    assert_eq!(player.queue(), before);
    let to = music.join("Зима.m3u8");
    let bytes = player.export_file("Зима", to.to_str().unwrap())?;
    assert_eq!(std::str::from_utf8(&bytes).unwrap(), "#EXTM3U\n./Снег и лёд.flac\n./#1.flac\n./03.flac\n");
    player.import_file(&bytes, to.to_str().unwrap())?;
    for bad in [&b"#EXTM3U\n"[..], b"file://remote/03.flac", b"\xFF", b"no.flac", b"03.flac\0"] {
        assert!(player.import_file(bad, "empty.m3u").is_err());
    }
    drop(player);
    let player = open()?;
    assert_eq!(player.playlists().len(), 3);
    assert_eq!(player.export_file("Зима (2)", to.to_str().unwrap())?, bytes);
    drop(player);
    fs::remove_dir_all(dir)?;
    Ok(())
}
