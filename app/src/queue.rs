use std::collections::{HashSet, VecDeque};
use std::io::{Error, Result};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(i32)]
pub enum Repeat {
    #[default]
    Off = 0,
    All = 1,
    One = 2,
}

/// Значения в order — номера треков в библиотеке. Перестановка меняет
/// только их порядок. Курсор указывает на место текущего трека в очереди.
pub(crate) struct Queue {
    order: Vec<usize>,
    cursor: usize,
    plain: Option<Vec<usize>>,
    heard: VecDeque<usize>,
    carried: bool,
    pub repeat: Repeat,
    pub revision: u64,
}

impl Queue {
    pub fn library(count: usize) -> Self {
        Self {
            order: (0..count).collect(),
            cursor: 0,
            plain: None,
            heard: VecDeque::new(),
            carried: false,
            repeat: Repeat::Off,
            revision: 0,
        }
    }

    #[cfg(target_os = "linux")]
    pub fn cursor(&self) -> usize { self.cursor }

    pub fn current(&self) -> usize {
        self.order[self.cursor]
    }

    // Только текущий и пять следующих. В PendingIntent уходит ключ, без пути к файлу.
    #[cfg(any(target_os = "android", test))]
    pub fn widget_rows(&self, tracks: &[super::Track]) -> Result<String> {
        let rows: Vec<_> = self.order.iter().enumerate().skip(self.cursor).take(6).map(|(pos, &i)| {
            let t = &tracks[i];
            let art = t.artwork();
            (pos, t.widget_key(), &*t.title, &*t.artist, art.as_ref().map(|a| a.path.to_string_lossy()),
             art.as_ref().is_some_and(|a| a.embedded), art.as_ref().map_or(0, super::Cover::key) as i64)
        }).collect();
        Ok(serde_json::to_string(&rows)?)
    }

    pub fn tracks(&self) -> &[usize] {
        &self.order
    }

    pub fn shuffled(&self) -> bool {
        self.plain.is_some()
    }

    pub fn previous(&self, restart: bool) -> usize {
        if restart { self.current() } else { self.order[self.cursor.saturating_sub(1)] }
    }

    /// Автоматический повтор одного не мешает кнопке «Дальше».
    /// Проход ограничен одним кругом, даже если ни один файл не открылся.
    pub fn following(&self, manual: bool, skipped: usize) -> Option<usize> {
        if !manual && self.repeat == Repeat::One {
            return (skipped == 0).then(|| self.current());
        }
        let count = self.order.len();
        let at = self.cursor + 1 + skipped;
        // При повторе всех обходим очередь до доигрывающего трека, не включая его.
        if skipped >= count - usize::from(self.carried) || (at >= count && self.repeat == Repeat::Off) {
            return None;
        }
        Some(self.order[at % count])
    }

    pub fn select(&mut self, track: usize) {
        let current = self.current();
        if current == track {
            return;
        }
        if self.carried {
            self.revision += 1;
            self.order.remove(self.cursor);
            if let Some(plain) = &mut self.plain {
                plain.retain(|&id| id != current);
            }
            self.carried = false;
        } else {
            self.remember(current);
            if self.order.get(self.cursor + 1) == Some(&track) {
                self.cursor += 1;
                return;
            }
            if self.cursor > 0 && self.order[self.cursor - 1] == track {
                self.cursor -= 1;
                return;
            }
        }
        self.locate(track);
    }

    fn locate(&mut self, track: usize) {
        self.cursor = self.order.iter().position(|&id| id == track).expect("текущий трек в очереди");
    }

    pub fn remember(&mut self, index: usize) {
        if self.heard.len() == 500 {
            self.heard.pop_front();
        }
        self.heard.push_back(index);
    }

    pub fn heard(&self) -> impl Iterator<Item = usize> + '_ {
        self.heard.iter().copied()
    }

    pub fn plain(&self) -> &[usize] {
        let order = self.plain.as_deref().unwrap_or(&self.order);
        if self.carried && order.first() == Some(&self.current()) { &order[1..] } else { order }
    }

    pub fn restore_shuffle(&mut self, order: Vec<usize>) {
        let current = self.current();
        let members: HashSet<_> = self.order.iter().copied().collect();
        // Сохранённые пути уже проверены на повторы при чтении.
        if order.len() == self.order.len() && order.iter().all(|id| members.contains(id)) {
            self.plain = Some(std::mem::replace(&mut self.order, order));
            self.locate(current);
        } else {
            self.mix();
        }
    }

    /// В случайном режиме меняется порядок, к которому вернёмся после его отключения.
    pub fn move_in_list(&mut self, from: usize, to: usize) {
        if self.carried {
            let current = self.current();
            let order = self.plain.as_mut().unwrap_or(&mut self.order);
            let pos = order.iter().position(|&id| id == current).unwrap();
            order.remove(pos);
            move_item(order, from, to);
            order.insert(pos, current);
            if !self.shuffled() {
                self.revision += 1;
            }
        } else if let Some(plain) = &mut self.plain {
            move_item(plain, from, to);
        } else {
            self.move_track(from, to).expect("позиции проверены в списке");
        }
    }

    /// После обхода меняются номера треков, но уже выбранный случайный порядок остаётся.
    pub fn rebind(&mut self, map: impl Fn(usize) -> Option<usize> + Copy, source: Option<Vec<usize>>, count: usize) {
        let old = self.current();
        let current = map(old).unwrap_or(count);
        let previous = self.plain.as_deref().unwrap_or(&self.order);
        let mut plain = source.unwrap_or_else(|| {
            previous.iter().filter(|&&id| !self.carried || id != old)
                .filter_map(|&id| map(id)).collect()
        });
        self.carried = !plain.contains(&current);
        if self.carried {
            // Доигрываем исчезнувший файл перед прежним следующим, без повтора начала.
            let after = previous.iter().skip_while(|&&id| id != old).skip(1)
                .find_map(|&id| map(id));
            let at = after.and_then(|next| plain.iter().position(|&id| id == next))
                .unwrap_or(plain.len());
            plain.insert(at, current);
        }
        self.heard = self.heard().filter_map(map).collect();
        if self.shuffled() {
            let mut pending = vec![false; count + 1];
            for &id in &plain {
                pending[id] = true;
            }
            let mut mixed = Vec::with_capacity(plain.len());
            for &id in &self.order {
                let mapped = if id == old { Some(current) } else { map(id) };
                if let Some(next) = mapped && pending[next] {
                    mixed.push(next);
                    pending[next] = false;
                }
            }
            let kept = mixed.len();
            mixed.extend(plain.iter().copied().filter(|&id| pending[id]));
            fastrand::shuffle(&mut mixed[kept..]);
            self.plain = Some(plain);
            self.order = mixed;
        } else {
            self.order = plain;
        }
        self.locate(current);
        self.revision += 1;
    }

    /// В том же источнике позиция известна. Порядок уже загружен.
    pub fn select_in_source(&mut self, at: usize) {
        self.cursor = at;
        self.heard.clear();
    }

    pub fn follows_source(&self) -> bool {
        !self.carried && !self.shuffled()
    }

    /// Выбор в библиотеке начинает новую очередь, включая ранее убранные треки.
    pub fn play_library(&mut self, count: usize, track: usize) {
        self.revision += 1;
        self.order.clear();
        self.order.extend(0..count);
        self.cursor = track;
        self.heard.clear();
        self.carried = false;
        if self.shuffled() {
            self.mix();
        }
    }

    pub fn continue_from(&mut self, tracks: Vec<usize>, count: usize) -> Result<()> {
        let mut seen = HashSet::with_capacity(tracks.len());
        if tracks.iter().any(|&id| id >= count || !seen.insert(id)) {
            return Err(Error::other(crate::i18n::tr("В списке есть неизвестный или повторный трек")));
        }
        self.start_list(tracks, self.current());
        Ok(())
    }

    pub fn start_list(&mut self, mut tracks: Vec<usize>, current: usize) {
        self.revision += 1;
        let at = tracks.iter().position(|&id| id == current);
        self.carried = at.is_none();
        if self.carried {
            tracks.insert(0, current);
        }
        self.order = tracks;
        self.cursor = at.unwrap_or(0);
        self.heard.clear();
        if self.shuffled() {
            self.mix();
        }
    }

    fn mix(&mut self) {
        let current = self.current();
        let heard: HashSet<_> = self.heard().collect();
        let plain = std::mem::take(&mut self.order);
        self.order.reserve(plain.len());
        self.order.extend(plain.iter().copied().filter(|id| *id != current && heard.contains(id)));
        self.cursor = self.order.len();
        self.order.push(current);
        self.order.extend(plain.iter().copied().filter(|id| *id != current && !heard.contains(id)));
        self.plain = Some(plain);
        self.shuffle_upcoming();
    }

    pub fn toggle_shuffle(&mut self) {
        if let Some(plain) = self.plain.take() {
            let current = self.current();
            self.revision += 1;
            self.order = plain;
            self.locate(current);
        } else {
            self.mix();
        }
    }

    pub fn shuffle_upcoming(&mut self) {
        self.revision += 1;
        fastrand::shuffle(&mut self.order[self.cursor + 1..]);
    }

    pub fn move_track(&mut self, from: usize, to: usize) -> Result<()> {
        if from >= self.order.len() || to >= self.order.len() {
            return Err(Error::other(crate::i18n::tr("Нет такой позиции в очереди")));
        }
        if from == to {
            return Ok(());
        }
        self.revision += 1;
        move_item(&mut self.order, from, to);
        if self.cursor == from {
            self.cursor = to;
        } else if from < self.cursor && self.cursor <= to {
            self.cursor -= 1;
        } else if to <= self.cursor && self.cursor < from {
            self.cursor += 1;
        }
        Ok(())
    }

    pub fn remove(&mut self, track: usize) {
        let current = self.current();
        if track == current {
            return;
        }
        let Some(at) = self.order.iter().position(|&id| id == track) else { return };
        self.revision += 1;
        self.order.remove(at);
        if at < self.cursor {
            self.cursor -= 1;
        }
        if let Some(plain) = &mut self.plain {
            plain.retain(|&id| id != track);
        }
    }

    pub fn put(&mut self, track: usize, next: bool) {
        let current = self.current();
        if track == current {
            return;
        }
        self.revision += 1;
        if let Some(old) = self.order.iter().position(|&id| id == track) {
            self.order.remove(old);
            if old < self.cursor {
                self.cursor -= 1;
            }
        }
        let at = if next { self.cursor + 1 } else { self.order.len() };
        self.order.insert(at, track);
        if let Some(plain) = &mut self.plain && !plain.contains(&track) {
            plain.push(track);
        }
    }

    /// Вставить всю подборку сразу. Уже стоящие в очереди остаются на месте.
    pub fn open_files(&mut self, mut insert: Vec<usize>, old_count: usize) -> bool {
        let first = insert[0];
        if insert.len() == 1 {
            if first < old_count && self.order.contains(&first) { insert.clear(); }
        } else if insert.iter().any(|&id| id < old_count) {
            let mut missing: HashSet<_> = insert.iter().copied().filter(|&id| id < old_count).collect();
            for id in &self.order {
                missing.remove(id);
                if missing.is_empty() { break; }
            }
            insert.retain(|id| *id >= old_count || missing.contains(id));
        }
        let changed = !insert.is_empty();
        if changed {
            self.revision += 1;
            if let Some(plain) = &mut self.plain {
                let at = plain.iter().position(|&id| id == self.order[self.cursor]).unwrap() + 1;
                plain.splice(at..at, insert.iter().copied());
            }
            let at = if self.order.is_empty() { 0 } else { self.cursor + 1 };
            self.order.splice(at..at, insert);
        }
        self.select(first);
        changed
    }
}

pub(super) fn move_item<T>(items: &mut [T], from: usize, to: usize) {
    if from < to {
        items[from..=to].rotate_left(1);
    } else if from > to {
        items[to..=from].rotate_right(1);
    }
}
