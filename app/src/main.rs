use gpui::{
    App, Bounds, ClickEvent, Context, RenderImage, SharedString, Window, WindowBounds, WindowOptions, div, img,
    prelude::*, px, relative, rgb, size, uniform_list,
};
use pereliv_session::{Command, Session, State, Track};
use std::collections::{HashMap, HashSet};
use std::io::{Error, Result};
use std::ops::Range;
use std::path::PathBuf;
use std::sync::{Arc, mpsc};
use std::time::Duration;

struct Tile {
    title: SharedString,
    artist: SharedString,
    cover: Option<Arc<RenderImage>>,
}

impl Tile {
    fn read(track: &Track, albums: &mut HashMap<u64, Option<Arc<RenderImage>>>) -> Self {
        let cover = track.artwork().and_then(|art| {
            let load = || Self::picture(track).inspect_err(|e| eprintln!("{}: {e}", track.title)).ok();
            if art.embedded { load() } else { albums.entry(art.key()).or_insert_with(load).clone() }
        });
        Self { title: track.title.clone().into(), artist: track.artist.clone().into(), cover }
    }

    fn picture(track: &Track) -> Result<Arc<RenderImage>> {
        let cover = image::load_from_memory(&track.cover()?).map_err(Error::other)?;
        let mut pixels = cover.thumbnail(168, 168).into_rgba8();
        // GPUI принимает кадры в BGRA.
        for pixel in pixels.chunks_exact_mut(4) {
            pixel.swap(0, 2);
        }
        Ok(Arc::new(RenderImage::new([image::Frame::new(pixels)])))
    }
}

enum Update {
    Tiles(Vec<Tile>),
    Status(State),
    Error(String),
}

fn run_player(
    folder: PathBuf,
    commands: mpsc::Receiver<Command>,
    updates: &async_channel::Sender<Update>,
) -> Result<()> {
    let mut session = Session::open(&folder)?;
    let mut previous = None;
    let mut command = Command::Poll;
    let mut loaded = 0;
    let mut albums = HashMap::new();
    loop {
        let state = session.apply(command)?;
        if previous != Some(state) {
            if updates.send_blocking(Update::Status(state)).is_err() {
                break;
            }
            previous = Some(state);
        }
        command = if loaded < session.tracks().len() {
            let tiles = session.tracks()[loaded..].iter().take(6)
                .map(|track| Tile::read(track, &mut albums)).collect::<Vec<_>>();
            loaded += tiles.len();
            if loaded == session.tracks().len() { albums = HashMap::new(); }
            if updates.send_blocking(Update::Tiles(tiles)).is_err() {
                break;
            }
            commands.try_recv().unwrap_or(Command::Poll)
        } else if state.playing {
            match commands.recv_timeout(Duration::from_millis(200)) {
                Ok(command) => command,
                Err(mpsc::RecvTimeoutError::Timeout) => Command::Poll,
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
            }
        } else {
            let Ok(command) = commands.recv() else { break };
            command
        };
    }
    Ok(())
}

struct Library {
    tiles: Vec<Tile>,
    visible: Range<usize>,
    state: Option<State>,
    error: Option<String>,
    commands: mpsc::Sender<Command>,
}

impl Library {
    fn open(folder: PathBuf, cx: &mut Context<Self>) -> Self {
        let (commands, receiver) = mpsc::channel();
        let (updates, events) = async_channel::bounded(4);
        std::thread::spawn(move || {
            if let Err(error) = run_player(folder, receiver, &updates) {
                let _ = updates.send_blocking(Update::Error(error.to_string()));
            }
        });
        cx.spawn(async move |view, cx| {
            while let Ok(update) = events.recv().await {
                let result = view.update(cx, |library, cx| {
                    match update {
                        Update::Tiles(items) => library.tiles.extend(items),
                        Update::Status(state) => {
                            library.error = state.output_lost.then(|| "Нет выхода звука".to_owned());
                            library.state = Some(state);
                        }
                        Update::Error(message) => {
                            eprintln!("{message}");
                            library.error = Some(message);
                        }
                    }
                    cx.notify();
                });
                if result.is_err() { break; }
            }
        }).detach();
        Self { tiles: Vec::new(), visible: 0..0, state: None, error: None, commands }
    }

    fn tile(&self, index: usize, side: f32, cx: &Context<Self>) -> impl IntoElement {
        let tile = &self.tiles[index];
        let selected = self.state.is_some_and(|s| s.index == index);
        div().id(index).w(px(side)).p(px(6.)).flex().flex_col().gap_1()
            .rounded_lg().cursor_pointer()
            .when(selected, |el| el.bg(rgb(0x394577)))
            .hover(|style| style.bg(rgb(0x2a3651)))
            .child(div().size(px(side - 12.)).rounded_md().bg(rgb(0x24374a))
                .when_some(tile.cover.clone(), |el, cover| el.child(img(cover).size_full().rounded_md())))
            .child(div().truncate().child(tile.title.clone()))
            .child(div().text_color(rgb(0xa6b2c7)).truncate().child(tile.artist.clone()))
            .on_click(cx.listener(move |view, _, _, _| view.send(Command::Select(index))))
    }

    fn send(&self, command: Command) {
        if self.commands.send(command).is_err() {
            eprintln!("Поток воспроизведения остановлен");
        }
    }

    fn controls(&self, state: State, cx: &Context<Self>) -> impl IntoElement {
        let button = |label: &'static str, command| {
            div().id(label).px_3().py_2().rounded_md().cursor_pointer()
                .bg(rgb(0x293950)).hover(|style| style.bg(rgb(0x415787)))
                .child(label).on_click(cx.listener(move |view, _, _, _| view.send(command)))
        };
        let progress = state.position_ms as f32 / state.duration_ms as f32;
        let seconds = state.position_ms / 1000;
        div().flex().flex_col().bg(rgb(0x152436)).child(
            div().id("seek").w_full().py_2().cursor_pointer()
                .child(div().bg(rgb(0x334663)).h(px(4.)).child(
                    div().h_full().bg(rgb(0x9284ff)).w(relative(progress))
                ))
                .on_click(cx.listener(move |view, event: &ClickEvent, window, _| {
                    let part = event.position().x / window.viewport_size().width;
                    view.send(Command::Seek((part * state.duration_ms as f32) as i64));
                }))
        ).child(
            div().flex().items_center().gap_3().px_4().pb_3()
                .child(button("Назад", Command::Previous))
                .child(if state.playing { button("Пауза", Command::Pause) }
                       else { button("Играть", Command::Play) })
                .child(button("Дальше", Command::Next))
                .when_some(self.tiles.get(state.index), |bar, item| {
                    bar.child(format!("{} · {}", item.title, item.artist))
                })
                .child(format!("{}:{:02}", seconds / 60, seconds % 60))
        )
    }
}

impl Render for Library {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let width = f32::from(window.viewport_size().width);
        let columns = ((width / 180.).ceil() as usize).max(1);
        let side = (width / columns as f32).floor().max(16.);
        let rows = self.tiles.len().div_ceil(columns);
        div().size_full().flex().flex_col().bg(rgb(0x101b29)).text_color(rgb(0xe4eaff))
            .text_sm()
            .child(div().p_3().text_lg().child(format!("Библиотека · {}", self.tiles.len())))
            .when_some(self.error.clone(), |root, message| root.child(div().p_3().child(message)))
            .child(uniform_list("grid", rows, cx.processor(move |view, range: Range<usize>, window, cx| {
                let visible = range.start * columns..(range.end * columns).min(view.tiles.len());
                if view.visible != visible {
                    // Общую текстуру освобождаем один раз, когда ушла последняя плитка альбома.
                    let mut images = visible.clone().filter_map(|i| view.tiles[i].cover.as_ref().map(|c| c.id))
                        .collect::<HashSet<_>>();
                    for i in view.visible.clone().filter(|i| !visible.contains(i)) {
                        if let Some(cover) = &view.tiles[i].cover && images.insert(cover.id)
                            && let Err(error) = window.drop_image(cover.clone()) {
                            eprintln!("Не удалось освободить текстуру: {error}");
                        }
                    }
                    view.visible = visible;
                }
                range.map(|row| {
                    let start = row * columns;
                    let end = (start + columns).min(view.tiles.len());
                    div().w_full().flex().children((start..end).map(|i| view.tile(i, side, cx)))
                }).collect()
            })).flex_1().min_h_0())
            .when_some(self.state, |root, state| root.child(self.controls(state, cx)))
    }
}

fn main() {
    let folder = std::env::args_os().nth(1).map(PathBuf::from)
        .expect("Укажи папку с тестовыми файлами 00.flac … 95.flac");
    gpui_platform::application().run(move |cx: &mut App| {
        cx.on_window_closed(|cx, _| cx.quit()).detach();
        let bounds = Bounds::centered(None, size(px(1200.), px(780.)), cx);
        cx.open_window(WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(bounds)),
            app_id: Some("ru.pereliv.blik".into()),
            ..Default::default()
        }, move |window, cx| {
            window.set_window_title("Перелив · Луч");
            cx.new(|cx| Library::open(folder, cx))
        }).detach_and_log_err(cx);
    });
}
