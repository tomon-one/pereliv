use super::*;
use crate::{Session, queue::move_item};

impl Playlist {
    pub(super) fn sort(&mut self, tracks: &[Track], state: &Value) {
        let by = state["listOrder"].as_str().unwrap_or("own");
        let down = state["listDown"] == true;
        self.sorted = (by != "own" || down).then(|| {
            let mut ids = self.tracks.clone();
            library::sort(&mut ids, tracks, by, down);
            ids
        });
    }
}

impl Profile {
    fn paths(&mut self, list: usize) -> Result<&mut Vec<Value>> {
        let value = if list == 0 { &mut self.lists["favorites"] }
            else { &mut self.lists["playlists"][list-1]["paths"] };
        if value.is_null() { *value = json!([]); }
        value.as_array_mut().ok_or_else(|| Error::other(crate::i18n::tr("Повреждён список")))
    }

    fn set_sort(&mut self, tracks: &[Track], by: &str, down: bool) -> Result<()> {
        let flip = self.state["listOrder"] == by && (self.state["listDown"] == true) != down;
        self.preferences([("listOrder", json!(by)), ("listDown", json!(down))])?;
        for list in &mut self.playlists {
            if flip && by != "own" && let Some(ids) = &mut list.sorted { ids.reverse(); }
            else { list.sort(tracks, &self.state); }
        }
        Ok(())
    }

    // Перетаскивание в отсортированном списке закрепляет именно видимый порядок.
    pub(super) fn move_sorted(&mut self, list: usize, from: usize, to: usize, tracks: &[Track]) -> Result<()> {
        let item = &self.playlists[list];
        let mut ids = item.tracks().to_vec();
        move_item(&mut ids, from, to);
        let mut swap: Vec<_> = item.slots.iter().copied().zip(ids.iter().map(|&id| json!(tracks[id].path))).collect();
        let exchange = |paths: &mut Vec<Value>, swap: &mut Vec<(usize, Value)>| {
            for (slot, path) in swap { std::mem::swap(&mut paths[*slot], path); }
        };
        exchange(self.paths(list)?, &mut swap);
        if let Err(e) = save(&self.dir, "lists.json", &self.lists) {
            exchange(self.paths(list)?, &mut swap);
            return Err(e);
        }
        self.playlists[list].tracks = ids;
        self.set_sort(tracks, "own", false)
    }

    // Изменяем только затронутую строку. Не копируем весь lists.json для отката.
    fn membership(&mut self, list: usize, id: usize, tracks: &[Track], add: bool) -> Result<()> {
        let item = &self.playlists[list];
        let at = item.tracks.iter().position(|&i| i == id);
        if add == at.is_some() { return Ok(()); }
        if let Some(pos) = at {
            let slot = item.slots[pos];
            let removed = self.paths(list)?.remove(slot);
            if let Err(e) = save(&self.dir, "lists.json", &self.lists) {
                self.paths(list)?.insert(slot, removed);
                return Err(e);
            }
            let item = &mut self.playlists[list];
            item.tracks.remove(pos);
            item.slots.remove(pos);
            for slot in &mut item.slots[pos..] { *slot -= 1; }
        } else {
            let track = &tracks[id];
            let path = track.path.to_str().ok_or_else(|| Error::other(crate::i18n::tr("Неверная кодировка пути")))?;
            let paths = self.paths(list)?;
            let slot = paths.len();
            paths.push(json!(path));
            let old = track.tags().map(|key| std::mem::replace(&mut self.lists["tags"][path], json!(key)));
            if let Err(e) = save(&self.dir, "lists.json", &self.lists) {
                self.paths(list)?.pop();
                if let Some(old) = old { self.lists["tags"][path] = old; }
                return Err(e);
            }
            let item = &mut self.playlists[list];
            item.tracks.push(id);
            item.slots.push(slot);
        }
        self.playlists[list].sort(tracks, &self.state);
        Ok(())
    }

    fn cover_path(&self, list: usize) -> Option<PathBuf> {
        let name = self.lists["playlists"][list.checked_sub(1)?]["cover"].as_str()?;
        if Path::new(name).file_name()?.to_str()? != name || !name.ends_with(".jpg") { return None; }
        let folder = self.dir.join("playlist-covers");
        if folder.is_symlink() { return None; }
        Some(folder.join(name))
    }

    fn change_cover(&mut self, list: usize, jpeg: &[u8]) -> Result<()> {
        let name = if jpeg.is_empty() { Value::Null } else {
            let folder = self.dir.join("playlist-covers");
            if folder.is_symlink() { return Err(Error::other(crate::i18n::tr("Папка обложек плейлистов заменена ссылкой"))); }
            fs::create_dir_all(&folder)?;
            let name = format!("{:016x}.jpg", fastrand::u64(..));
            atomic(&folder, &name, |file| file.write_all(jpeg))?;
            json!(name)
        };
        let old = std::mem::replace(&mut self.lists["playlists"][list-1]["cover"], name);
        if let Err(e) = save(&self.dir, "lists.json", &self.lists) {
            if let Some(path) = self.cover_path(list) { let _ = fs::remove_file(path); }
            self.lists["playlists"][list-1]["cover"] = old;
            return Err(e);
        }
        Ok(())
    }
}

impl Session {
    pub fn list_cover(&self, list: usize) -> Option<PathBuf> {
        self.profile.as_ref()?.cover_path(list).filter(|p| p.symlink_metadata().is_ok_and(|s| s.is_file()))
    }

    pub(crate) fn sync_lists(&mut self) -> Result<()> {
        if let Source::List(id) = self.source && self.list(id)? != self.queue.plain() {
            self.apply_order(None)?;
        }
        Ok(())
    }

    pub fn sorting(&self, lists: bool) -> (&str, bool) {
        let state = self.profile.as_ref().map_or(&Value::Null, |p| &p.state);
        if lists { (state["listOrder"].as_str().unwrap_or("own"), state["listDown"] == true) }
        else { (state["order"].as_str().unwrap_or("artist"), state["down"] == true) }
    }

    fn arrange(&mut self, by: &str, down: bool, movement: Option<(usize,usize)>) -> Result<Vec<usize>> {
        let (old, reverse) = self.sorting(false);
        if movement.is_none() && (old, reverse) == (by, down) { return Ok(Vec::new()); }
        let flip = old == by && reverse != down;
        let mut ids: Vec<_> = (0..self.available).collect();
        let data = self.profile.as_mut().unwrap();
        if let Some((from, to)) = movement {
            if from >= ids.len() || to >= ids.len() { return Err(Error::other(crate::i18n::tr("Нет такой позиции в библиотеке"))); }
            move_item(&mut ids, from, to);
            let tracks = &self.tracks[..self.available];
            // Повторное перетаскивание двигает готовые записи вместе с их тегами.
            let own = data.lists["own"].as_array();
            if own.is_some_and(|rows| rows.len() == tracks.len() && rows.iter().zip(tracks)
                .all(|(item,t)| item["path"].as_str() == t.path.to_str())) {
                move_item(data.lists["own"].as_array_mut().unwrap(), from, to);
                if let Err(e) = save(&data.dir, "lists.json", &data.lists) {
                    move_item(data.lists["own"].as_array_mut().unwrap(), to, from);
                    return Err(e);
                }
            } else {
                let mut next = ids.iter().map(|&i| json!({"path":tracks[i].path,"tags":tracks[i].key}));
                let mut rows = Vec::with_capacity(ids.len());
                if let Some(own) = own.filter(|v| !v.is_empty()) {
                    let index = Index::new(tracks, tracks.len());
                    for entry in own {
                        if index.find(&entry["path"], &entry["tags"]).is_none() { rows.push(entry.clone()); }
                        else if let Some(item) = next.next() { rows.push(item); }
                    }
                }
                rows.extend(next);
                let old = std::mem::replace(&mut data.lists["own"], Value::Array(rows));
                if let Err(e) = save(&data.dir, "lists.json", &data.lists) {
                    data.lists["own"] = old;
                    return Err(e);
                }
            }
        } else if flip {
            ids.reverse();
        } else if by == "own" {
            library::sort(&mut ids, &self.tracks, "artist", false);
            if let Some(own) = data.lists["own"].as_array().filter(|o| !o.is_empty()) {
                let index = Index::new(&self.tracks[..self.available], self.available);
                ids = index.own_order(own, &HashMap::new(), self.available, ids.into_iter());
            }
            if down { ids.reverse(); }
        } else {
            library::sort(&mut ids, &self.tracks, by, down);
        }
        if data.state["order"] != by || (data.state["down"] == true) != down {
            data.preferences([("order", json!(by)), ("down", json!(down))])?;
        }
        if ids.iter().copied().eq(0..ids.len()) { return Ok(Vec::new()); }
        ids.extend(self.available..self.playable);
        self.apply_order(Some(&ids))?;
        Ok(ids)
    }

    fn clear_data(&mut self, mask: i32) -> Result<Vec<usize>> {
        if !(1..32).contains(&mask) { return Err(Error::other(crate::i18n::tr("Выбери данные для очистки"))); }
        let data = self.profile.as_mut().unwrap();
        let mut removed = Vec::new();
        let mut covers = Vec::new();
        if mask & 16 != 0 {
            covers.extend((1..data.playlists.len()).filter_map(|i| data.cover_path(i)));
        }
        for (flag, key) in [(4, "own"), (8, "favorites"), (16, "playlists")] {
            if mask & flag != 0 && data.lists[key].as_array().is_some_and(|v| !v.is_empty()) {
                removed.push((key, std::mem::replace(&mut data.lists[key], json!([]))));
            }
        }
        if !removed.is_empty() {
            if let Err(e) = save(&data.dir, "lists.json", &data.lists) {
                for (key, value) in removed { data.lists[key] = value; }
                return Err(e);
            }
            if mask & 16 != 0 { data.playlists.truncate(1); }
            if mask & 8 != 0 {
                let fav = &mut data.playlists[0];
                fav.tracks = Vec::new();
                fav.slots = Vec::new();
                fav.sorted = None;
            }
            if let Source::List(id) = self.source && mask & (if id == 0 { 8 } else { 16 }) != 0 {
                self.source = Source::Manual;
                self.pending_save = true;
            }
            for path in covers {
                if !path.parent().unwrap().is_symlink() && let Err(e) = fs::remove_file(path)
                    && e.kind() != ErrorKind::NotFound { eprintln!("{}", crate::i18n::cleanup_failed(&e)); }
            }
        }
        if mask & 2 != 0 {
            self.stop_sweep();
            let saved = library::clear_gains(&self.profile.as_ref().unwrap().dir);
            if saved.is_ok() {
                for t in &mut self.tracks[..self.available] {
                    t.measured = false;
                    t.write_later = false;
                    t.gain_db = t.tag_gain_db.unwrap_or_default().min(0.);
                }
                self.retune();
            }
            self.start_sweep();
            saved?;
        }
        let (by, down) = self.sorting(false);
        if mask & 4 != 0 && by == "own" {
            let mut ids: Vec<_> = (0..self.available).collect();
            library::sort(&mut ids, &self.tracks, "artist", down);
            if !ids.iter().copied().eq(0..self.available) {
                ids.extend(self.available..self.playable);
                self.apply_order(Some(&ids))?;
                return Ok(ids);
            }
        }
        Ok(Vec::new())
    }

    // Одинаковые команды для JNI и Qt. Номера библиотеки меняются только при её перестановке.
    pub fn collection(&mut self, op: &str, list: i32, row: i32, text: &str, jpeg: &[u8]) -> Result<Vec<usize>> {
        let text = text.trim();
        if self.playlists().is_empty() { return Err(Error::other(crate::i18n::tr("Списки не открыты"))); }
        if !self.tracks.is_empty() { self.poll()?; }
        if op == "clear" { return self.clear_data(list); }
        if op == "move" { return self.arrange("own", false, Some((list as usize, row as usize))); }
        if op == "sort" {
            if !matches!(text, "artist"|"title"|"album"|"added"|"own") { return Err(Error::other(crate::i18n::tr("Неизвестный порядок"))); }
            if list < 0 { return self.arrange(text, row != 0, None); }
            self.profile.as_mut().unwrap().set_sort(&self.tracks, text, row != 0)?;
            self.sync_lists()?;
            return Ok(Vec::new());
        }
        let list = list as usize;
        let data = self.profile.as_mut().unwrap();
        if op == "new_with_track" {
            let id = row as usize;
            if id >= self.available { return Err(Error::other(crate::i18n::tr("Трек недоступен"))); }
            data.create(text, &self.tracks, &[id])?;
            return Ok(Vec::new());
        }
        if matches!(op, "new"|"save") {
            let ids = if op == "save" { self.queue.tracks() } else { &[] };
            if ids.iter().any(|&id| id >= self.playable) {
                return Err(Error::other(crate::i18n::tr("Дождись окончания недоступного трека")));
            }
            data.create(text, &self.tracks, ids)?;
            return Ok(Vec::new());
        }
        if list >= data.playlists.len() || list == 0 && !matches!(op, "add"|"remove") {
            return Err(Error::other(crate::i18n::tr("Нет такого плейлиста")));
        }
        let old = data.cover_path(list);
        match op {
            "add"|"remove" => {
                if row as usize >= self.available { return Err(Error::other(crate::i18n::tr("Трек недоступен"))); }
                data.membership(list, row as usize, &self.tracks, op == "add")?;
                if self.source == Source::List(list) { self.sync_lists()?; }
                return Ok(Vec::new());
            }
            "rename" => {
                if text.is_empty() || data.playlists.iter().enumerate().any(|(i,p)| i != list && p.name == text) {
                    return Err(Error::other(crate::i18n::tr("Введи новое название плейлиста")));
                }
                let old = std::mem::replace(&mut data.lists["playlists"][list-1]["name"], json!(text));
                if let Err(e) = save(&data.dir, "lists.json", &data.lists) {
                    data.lists["playlists"][list-1]["name"] = old;
                    return Err(e);
                }
                data.playlists[list].name = text.into();
                if self.source == Source::List(list) { self.pending_save = true; }
                return Ok(Vec::new());
            }
            "delete" => {
                let removed = data.lists["playlists"].as_array_mut().unwrap().remove(list-1);
                if let Err(e) = save(&data.dir, "lists.json", &data.lists) {
                    data.lists["playlists"].as_array_mut().unwrap().insert(list-1, removed);
                    return Err(e);
                }
                data.playlists.remove(list);
                if let Source::List(id) = self.source {
                    if id == list { self.source = Source::Manual; self.pending_save = true; }
                    else if id > list { self.source = Source::List(id-1); }
                }
            }
            "cover" => data.change_cover(list, jpeg)?,
            _ => return Err(Error::other(crate::i18n::tr("Неизвестное действие со списком"))),
        }
        if let Some(old) = old && !(1..data.playlists.len()).any(|i| data.cover_path(i).as_ref() == Some(&old))
            && let Err(e) = fs::remove_file(old) && e.kind() != ErrorKind::NotFound {
            eprintln!("{}", crate::i18n::old_cover(&e));
        }
        Ok(Vec::new())
    }
}
