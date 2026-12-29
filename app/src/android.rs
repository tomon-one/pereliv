use super::{Changes, Command, Cover, Editor, Focus, Rename, Repeat, Session, Source};
use jni::{
    EnvUnowned, JValue, refs::Reference, errors::ThrowRuntimeExAndDefault, jni_sig, jni_str,
    objects::{JByteArray, JIntArray, JObject, JString},
};
use std::cell::RefCell;
use std::io;
use std::path::Path;

// Служба вызывает все методы на одном HandlerThread. При его остановке
// освобождается и Player, указатели через Java не передаются.
#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_setLanguage<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, code: JString<'a>,
) {
    env.with_env(|env| -> Result<_, Failure> {
        pereliv_engine::i18n::set_language(&code.try_to_string(env)?);
        Ok(())
    }).resolve::<ThrowRuntimeExAndDefault>()
}

thread_local! {
    pub(super) static DOCUMENTS: RefCell<Vec<std::path::PathBuf>> = const { RefCell::new(Vec::new()) };
    static SESSION: RefCell<Option<Session>> = const { RefCell::new(None) };
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_musicDocuments<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, tree: JObject<'a>, paths: JString<'a>,
) {
    use std::os::fd::FromRawFd;
    env.with_env(|env| -> Result<_, Failure> {
        let paths: Vec<std::path::PathBuf> = serde_json::from_str(&paths.try_to_string(env)?)?;
        if !paths.is_empty() && pereliv_engine::DOCUMENT_READER.get().is_none() {
            let vm = env.get_java_vm()?;
            let tree = env.new_global_ref(&tree)?;
            pereliv_engine::DOCUMENT_READER.get_or_init(|| Box::new(move |path| {
                let fd = vm.attach_current_thread(|env| -> jni::errors::Result<i32> {
                    let name = env.new_string(path.to_string_lossy())?;
                    env.call_method(&*tree, jni_str!("open"), jni_sig!("(Ljava/lang/String;)I"),
                        &[JValue::Object(&name)])?.i()
                }).map_err(io::Error::other)?;
                if fd < 0 { return Err(io::ErrorKind::NotFound.into()); }
                // MusicTree.open передаёт владение через detachFd.
                Ok(unsafe { std::fs::File::from_raw_fd(fd) })
            }));
        }
        DOCUMENTS.set(paths);
        Ok(())
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Jni(#[from] jni::errors::Error),
    #[error(transparent)]
    Player(#[from] io::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
}

fn session<T>(run: impl FnOnce(&mut Session) -> io::Result<T>) -> io::Result<T> {
    SESSION.with_borrow_mut(|current| {
        run(current.as_mut().ok_or_else(|| io::Error::other(crate::i18n::tr("Плеер ещё не открыт")))?)
    })
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_open<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, folder: JString<'a>, dir: JString<'a>, recovered: JString<'a>,
    backup: JString<'a>, documents: JString<'a>, audible: bool,
) -> i32 {
    env.with_env(|env| -> Result<_, Failure> {
        let path = folder.try_to_string(env)?;
        let folder = std::path::Path::new(&path);
        let dir = dir.try_to_string(env)?;
        let changes = if recovered.is_null() { Changes::default() }
            else { serde_json::from_str(&recovered.try_to_string(env)?)? };
        let dir = Path::new(&dir);
        let (profile, warning) = if backup.is_null() {
            (super::Profile::open(dir)?, None)
        } else {
            super::Profile::mobile(dir, Path::new(&backup.try_to_string(env)?), Path::new(&documents.try_to_string(env)?))?
        };
        let mut player = if backup.is_null() || !recovered.is_null() {
            Session::start(folder, Some(profile), changes)?
        } else {
            Session::start_inner(folder, Some(profile), changes, super::Startup::Mobile)?
        };
        // Громкостью музыки управляет Android. Стенд и демо остаются беззвучными.
        if audible { player.set_volume(1.0); }
        if let Some(message) = warning { player.issues.push(message.into()); }
        if !recovered.is_null() { player.save()?; }
        let count = player.tracks().len();
        SESSION.set(Some(player));
        Ok(count as i32)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_close<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>,
) {
    env.with_env(|_| -> Result<_, Failure> {
        SESSION.set(None);
        Ok(())
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_supportsAudio<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, extension: JString<'a>,
) -> bool {
    env.with_env(|env| -> Result<_, Failure> {
        Ok(super::library::supported(&extension.try_to_string(env)?.to_ascii_lowercase()))
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_usesFile<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, path: JString<'a>,
) -> bool {
    env.with_env(|env| -> Result<_, Failure> {
        let path = path.try_to_string(env)?;
        Ok(SESSION.with_borrow(|current| current.as_ref().is_some_and(|s|
            s.tracks[s.available..].iter().any(|t| t.path == Path::new(&path)))))
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_openFile<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, path: JString<'a>, name: JString<'a>,
) -> i32 {
    env.with_env(|env| -> Result<_, Failure> {
        let path = path.try_to_string(env)?;
        let name = (!name.is_null()).then(|| name.try_to_string(env)).transpose()?;
        Ok(session(|player| {
            let before = player.tracks.len();
            player.open_files(&[Path::new(&path)])?;
            if let Some(track) = player.tracks.get_mut(before) && !track.tagged
                && let Some(name) = name.filter(|s| !s.trim().is_empty()) {
                track.key.replace_range(..track.title.len(), &name);
                track.title = name.into();
            }
            Ok(player.tracks().len() as i32)
        })?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_layout<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>,
) -> JIntArray<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let view = session(|s| s.profile.as_ref().map(|p| p.layout())
            .ok_or_else(|| io::Error::other(crate::i18n::tr("Профиль не открыт"))))?;
        let values = [view.row, view.columns, view.clock, view.listening as i32];
        let array = env.new_int_array(values.len())?;
        array.set_region(env, 0, &values)?;
        Ok(array)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_setLayout<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, key: JString<'a>, value: i32,
) {
    env.with_env(|env| -> Result<_, Failure> {
        let key = key.try_to_string(env)?;
        Ok(session(|s| s.profile.as_mut().ok_or_else(|| io::Error::other(crate::i18n::tr("Профиль не открыт")))?
            .set_layout(&key, value))?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_sound<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>,
) -> JIntArray<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let sound = session(|s| Ok(s.sound))?;
        let values = [sound.blend_ms as i32, sound.back_ms as i32, sound.leveling as i32, sound.direct as i32];
        let array = env.new_int_array(values.len())?;
        array.set_region(env, 0, &values)?;
        Ok(array)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_setSound<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, blend: i32, back: i32, leveling: bool, direct: bool,
) {
    env.with_env(|_| -> Result<(), Failure> {
        session(|s| s.set_sound(super::Sound {
            blend_ms: blend as u32, back_ms: back as u32, leveling, direct,
        }))?;
        Ok(())
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_look<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, patch: JString<'a>, year: i32, day: i32,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let patch = patch.try_to_string(env)?;
        Ok(env.new_string(session(|s| s.look(&patch, year, day))?)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_resetSettings<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>,
) {
    env.with_env(|_| session(Session::reset_settings).map_err(Failure::from)).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_journal<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, flags: i32,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let data = session(|s| s.profile.as_mut().unwrap().journal(flags))?;
        Ok(env.new_string(data)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_notices<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>,
) -> JString<'a> {
    env.with_env(|env| env.new_string(super::NOTICES)).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_scene<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, index: i32,
) -> JByteArray<'a> {
    env.with_env(|env| env.byte_array_from_slice(super::seasons::scene(index)))
        .resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_editor<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, index: i32, file_only: bool,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let snapshot = session(|player| {
            let track = player.library().get(index as usize).ok_or_else(|| io::Error::other(crate::i18n::tr("Нет такого трека")))?;
            if file_only {
                Ok(serde_json::json!({"path": track.path, "stamp": track.stamp}).to_string())
            } else {
                Ok(serde_json::to_string(&track.editor()?)?)
            }
        })?;
        Ok(env.new_string(snapshot)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_prepareCover<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, fd: i32,
) -> JByteArray<'a> {
    use std::os::fd::BorrowedFd;
    env.with_env(|env| -> Result<_, Failure> {
        // Kotlin удерживает ParcelFileDescriptor открытым на всё время вызова.
        let file = unsafe { BorrowedFd::borrow_raw(fd) }.try_clone_to_owned()?;
        let jpeg = Editor::prepare_cover(std::fs::File::from(file))?;
        Ok(env.byte_array_from_slice(&jpeg)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_nameByTags<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, artist: JString<'a>, title: JString<'a>,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        Ok(env.new_string(super::name_by_tags(&artist.try_to_string(env)?, &title.try_to_string(env)?))?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_renamePlan<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let rows = session(|player| Ok(Rename::plan(player.library())))?;
        Ok(env.new_string(serde_json::to_string(&rows)?)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_rename<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, snapshot: JString<'a>, selected: JByteArray<'a>,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let rows: Vec<Rename> = serde_json::from_str(&snapshot.try_to_string(env)?)?;
        let selected = env.convert_byte_array(&selected)?;
        if rows.len() != selected.len() { return Err(io::Error::other(crate::i18n::tr("Список файлов изменился")).into()); }
        let result = Rename::apply(rows.into_iter().zip(selected).filter_map(|(r, on)| (on == 1).then_some(r)));
        Ok(env.new_string(serde_json::to_string(&result)?)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_mediaTarget<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, path: JString<'a>, stamp: JString<'a>, stem: JString<'a>,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let path = path.try_to_string(env)?;
        let stamp = serde_json::from_str(&stamp.try_to_string(env)?)?;
        let dest = super::edit::media_target(Path::new(&path), stamp, &stem.try_to_string(env)?)?;
        Ok(env.new_string(dest.to_string_lossy())?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_stamp<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, path: JString<'a>,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let stat = pereliv_engine::media_metadata(Path::new(&path.try_to_string(env)?))?;
        if !stat.is_file() { return Err(io::Error::other(crate::i18n::tr("Нужен обычный файл")).into()); }
        Ok(env.new_string(serde_json::to_string(&super::library::Stamp::from_metadata(&stat)?)?)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

// Снимок передаётся внутри приложения. Проверка звука не занимает поток команд плеера.
#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_saveTrack<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, snapshot: JString<'a>, title: JString<'a>,
    artist: JString<'a>, album: JString<'a>, year: JString<'a>, genre: JString<'a>, stem: JString<'a>, jpeg: JByteArray<'a>, copy: JString<'a>,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let editor: Editor = serde_json::from_str(&snapshot.try_to_string(env)?)?;
        let picture = (!jpeg.is_null()).then(|| env.convert_byte_array(&jpeg)).transpose()?;
        let fields = [
            title.try_to_string(env)?, artist.try_to_string(env)?,
            album.try_to_string(env)?, year.try_to_string(env)?, genre.try_to_string(env)?,
        ];
        let change = if copy.is_null() {
            editor.save(fields.each_ref().map(String::as_str), picture, &stem.try_to_string(env)?)?
        } else {
            let path = copy.try_to_string(env)?;
            let edit = editor.write_to(fields.each_ref().map(String::as_str), picture, Some(Path::new(&path)))?;
            Changes { edit, ..Default::default() }
        };
        Ok(env.new_string(serde_json::to_string(&change)?)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_librarySummary<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        Ok(env.new_string(session(|s| Ok(s.library_summary()))?)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_eraseNow<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, setting: i32,
) -> bool {
    env.with_env(|_| -> Result<_, Failure> {
        Ok(session(|s| {
            if setting >= 0 { s.set_erase_now(setting == 1)?; }
            Ok(s.erase_now())
        })?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_refresh<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, change: JString<'a>, reread: bool,
) -> JIntArray<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let changes = if change.is_null() { Changes { reread, ..Default::default() } }
            else { serde_json::from_str(&change.try_to_string(env)?)? };
        let Some(reuse) = session(|player| {
            let reuse = player.refresh_files(changes)?;
            if !change.is_null() && player.pending_save { player.save()?; }
            Ok(reuse)
        })? else {
            return Ok(JIntArray::default());
        };
        let indices: Vec<_> = reuse.into_iter().map(|old| old.map_or(-1, |i| i as i32)).collect();
        let array = env.new_int_array(indices.len())?;
        array.set_region(env, 0, &indices)?;
        Ok(array)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_refreshCovers<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, allowed: bool,
) -> JIntArray<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let changed = session(|player| Ok(super::covers::Pictures::refresh_albums(
            &mut player.tracks[..player.available], allowed,
        )))?;
        if changed.is_empty() { return Ok(JIntArray::default()); }
        let array = env.new_int_array(changed.len())?;
        array.set_region(env, 0, &changed)?;
        Ok(array)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_readError<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, index: i32,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let error = session(|player| Ok(player.issues.get(index as usize).map(ToString::to_string)))?;
        match error {
            Some(message) => Ok(env.new_string(message)?),
            None => Ok(JString::default()),
        }
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_currentAlbum<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, index: i32,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let album = session(|player| Ok(player.tracks().get(index as usize)
            .map(|track| track.album().to_owned()).unwrap_or_default()))?;
        Ok(env.new_string(album)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_track<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, index: i32,
) -> JObject<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let (title, artist, path, embedded, key, seconds) = session(|player| {
            let item = player.tracks().get(index as usize)
                .ok_or_else(|| io::Error::other(crate::i18n::tr("Нет такого трека")))?;
            let source = item.artwork();
            let path = source.as_ref().map(|s| s.path.to_string_lossy().into_owned());
            let embedded = source.as_ref().is_some_and(|s| s.embedded);
            let key = source.as_ref().map_or(0, Cover::key);
            Ok((item.title.clone(), item.artist.clone(), path, embedded, key, item.duration_ms / 1000))
        })?;
        let title = env.new_string(title.as_ref())?;
        let artist = env.new_string(artist.as_ref())?;
        let path = match path {
            Some(path) => env.new_string(path)?,
            None => JString::default(),
        };
        Ok(env.new_object(
            jni_str!("ru/pereliv/blik/Track"),
            jni_sig!("(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;ZJI)V"),
            &[JValue::Object(&title), JValue::Object(&artist), JValue::Object(&path),
              JValue::Bool(embedded), JValue::Long(key as i64), JValue::Int(seconds as i32)],
        )?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_thumbnail<'a>(
    mut env: EnvUnowned<'a>, native: JObject<'a>, path: JString<'a>, embedded: bool,
    key: i64, cache: JString<'a>, side: i32, cached_only: bool,
) -> JByteArray<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let path = path.try_to_string(env)?;
        let cache = cache.try_to_string(env)?;
        let source = Cover::reopen(Path::new(&path), embedded, key as u64)?;
        let cache = Path::new(&cache);
        let bytes = if cached_only {
            let Some(bytes) = source.cached_thumbnail(cache, side as u32)? else {
                return Ok(JByteArray::default());
            };
            bytes
        } else {
            source.thumbnail_with(cache, side as u32, |bytes| {
                // На телефоне JPEG можно уменьшить прямо при декодировании.
                // Не копируем в Java большие оригиналы.
                if bytes.len() <= 4 << 20 && bytes.starts_with(&[0xff, 0xd8]) {
                    let input = env.byte_array_from_slice(bytes).map_err(io::Error::other)?;
                    let output = env.call_method(&native, jni_str!("scaledJpeg"), jni_sig!("([BI)[B"),
                        &[JValue::Object(&input), JValue::Int(side)])
                        .and_then(|v| v.l()).map_err(io::Error::other)?;
                    if !output.is_null() {
                        let jpeg = env.cast_local::<JByteArray>(output).map_err(io::Error::other)?;
                        return env.convert_byte_array(jpeg).map_err(io::Error::other);
                    }
                }
                pereliv_engine::cover::shrink(bytes, side as u32).map_err(io::Error::other)
            })?
        };
        Ok(env.byte_array_from_slice(&bytes)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_catalogSearch<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, artist: JString<'a>, title: JString<'a>, shop: bool,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let artist = artist.try_to_string(env)?;
        let title = title.try_to_string(env)?;
        let requests = session(|s| s.catalog_requests(&artist, &title, shop))?;
        Ok(env.new_string(serde_json::to_string(&requests)?)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_catalogResults<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, artist: JString<'a>, title: JString<'a>, shop: bool,
    apple: JByteArray<'a>, deezer: JByteArray<'a>,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let artist = artist.try_to_string(env)?;
        let title = title.try_to_string(env)?;
        let a = env.convert_byte_array(&apple)?;
        let d = env.convert_byte_array(&deezer)?;
        let result = session(|s| s.network()?.results(&artist, &title, shop, &a, &d))?;
        Ok(env.new_string(result)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_catalogDetail<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, album: i64, image: JString<'a>,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let request = if album > 0 { session(|s| s.network()?.album(album as u64))? }
            else {
                let url = image.try_to_string(env)?;
                session(|s| s.network()?.image(&url))?
            };
        Ok(env.new_string(serde_json::to_string(&request)?)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_albumYear<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, data: JByteArray<'a>,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        match super::catalog::album_year(&env.convert_byte_array(&data)?) {
            Some(year) => Ok(env.new_string(year)?),
            None => Ok(JString::default()),
        }
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_catalogCover<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, data: JByteArray<'a>,
) -> JByteArray<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let bytes = env.convert_byte_array(&data)?;
        let jpeg = pereliv_engine::cover::shrink(&bytes, pereliv_engine::cover::SIDE).map_err(io::Error::other)?;
        Ok(env.byte_array_from_slice(&jpeg)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_network<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let data = session(|s| Ok(serde_json::to_string(&s.network()?)?))?;
        Ok(env.new_string(data)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_setNetwork<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, online: bool, apple: bool, shops: bool, proxy: JString<'a>,
) {
    env.with_env(|env| -> Result<_, Failure> {
        let proxy = proxy.try_to_string(env)?;
        Ok(session(|s| s.set_network(super::Network { online, apple, shops, proxy: &proxy }))?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_reminders<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, setting: i32,
) -> i32 {
    env.with_env(|_| -> Result<_, Failure> {
        Ok(session(|s| s.profile.as_ref().ok_or_else(|| io::Error::other(crate::i18n::tr("Профиль не открыт")))?.reminders(setting))?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_nextSeason<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, missing: i32, year: i32, day: i32,
) -> JIntArray<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let next = super::seasons::next(missing, year, day).ok_or_else(|| io::Error::other(crate::i18n::tr("Нет сезонных тем")))?;
        let array = env.new_int_array(next.len())?;
        array.set_region(env, 0, &next)?;
        Ok(array)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_backups<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, flags: i32,
) -> i32 {
    env.with_env(|_| -> Result<_, Failure> {
        Ok(session(|s| s.profile.as_ref().ok_or_else(|| io::Error::other(crate::i18n::tr("Профиль не открыт")))?.backups(flags))?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_exportCollection<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, playlist: JString<'a>,
) -> JByteArray<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let name = playlist.try_to_string(env)?;
        let bytes = session(|player| player.export_file(&name, ""))?;
        Ok(env.byte_array_from_slice(&bytes)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_importCollection<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, path: JString<'a>, origin: JString<'a>,
) -> JObject<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let bytes = std::fs::read(path.try_to_string(env)?)?;
        let origin = origin.try_to_string(env)?;
        let (message, order) = session(|player| player.import_file(&bytes, &origin))?;
        let indices: Vec<_> = order.unwrap_or_default().into_iter().map(|id| id as i32).collect();
        let array = env.new_int_array(indices.len())?;
        array.set_region(env, 0, &indices)?;
        let text = env.new_string(message)?;
        Ok(env.new_object(
            jni_str!("ru/pereliv/blik/ImportResult"), jni_sig!("(Ljava/lang/String;[I)V"),
            &[JValue::Object(&text), JValue::Object(&array)],
        )?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_collection<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, op: JString<'a>, list: i32, row: i32, text: JString<'a>, jpeg: JByteArray<'a>,
) -> JIntArray<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let op = op.try_to_string(env)?;
        let text = text.try_to_string(env)?;
        let jpeg = if jpeg.is_null() { Vec::new() } else { env.convert_byte_array(&jpeg)? };
        let ids = session(|player| {
            if op == "search" { return Ok(player.search(&text)); }
            let order = player.collection(&op, list, row, &text, &jpeg)?;
            Ok(order.into_iter().map(|id| id as i32).collect())
        })?;
        let array = env.new_int_array(ids.len())?;
        array.set_region(env, 0, &ids)?;
        Ok(array)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_sorting<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, lists: bool,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let value = session(|player| {
            let (by, down) = player.sorting(lists);
            Ok(if down { format!("-{by}") } else { by.to_owned() })
        })?;
        Ok(env.new_string(value)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_listCover<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, list: i32,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        match session(|player| Ok(player.list_cover(list as usize)))? {
            Some(path) => Ok(env.new_string(path.to_string_lossy())?),
            None => Ok(JString::default()),
        }
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_listName<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, index: i32,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let name = session(|player| Ok(player.playlists().get(index as usize).map(|p| p.name.clone())))?;
        match name {
            Some(name) => Ok(env.new_string(name)?),
            None => Ok(JString::default()),
        }
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_widget<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let json = session(|player| player.queue.widget_rows(player.tracks()))?;
        Ok(env.new_string(json)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_order<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, list: i32,
) -> JIntArray<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let order: Vec<i32> = session(|player| {
            let tracks = if list < 0 { player.queue() } else { player.list(list as usize)? };
            Ok(tracks.iter().map(|&index| index as i32).collect())
        })?;
        let array = env.new_int_array(order.len())?;
        array.set_region(env, 0, &order)?;
        Ok(array)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_command<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, action: JString<'a>, value: i64, target: i32, list: i32,
    results: JIntArray<'a>,
) -> JObject<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let command = match action.try_to_string(env)?.as_str() {
            "SELECT" => Command::Select(value as usize),
            "USE_LIST" => Command::UseList(list as usize),
            "PLAY_LIST" => Command::PlayList { list: list as usize, at: value as usize },
            "MOVE_IN_LIST" => Command::MoveInList {
                list: list as usize, from: value as usize, to: target as usize,
            },
            "PLAY" => Command::Play,
            "PAUSE" => Command::Pause,
            "GAIN" => Command::Focus(Focus::Full),
            "DUCK" => Command::Focus(Focus::Duck),
            "HOLD" => Command::Focus(Focus::Hold),
            "NEXT" => Command::Next,
            "PREVIOUS" => Command::Previous,
            "SEEK" => Command::Seek(value),
            "REPEAT_OFF" => Command::Repeat(Repeat::Off),
            "REPEAT_ALL" => Command::Repeat(Repeat::All),
            "REPEAT_ONE" => Command::Repeat(Repeat::One),
            "SHUFFLE" => Command::ToggleShuffle,
            "SHUFFLE_UPCOMING" => Command::ShuffleUpcoming,
            "PLAY_NEXT" => Command::PlayNext(value as usize),
            "ADD_TO_END" => Command::AddToEnd(value as usize),
            "REMOVE" => Command::Remove(value as usize),
            "MOVE" => Command::Move { from: value as usize, to: target as usize },
            "PLAY_WIDGET" => Command::PlayWidget { at: target as usize, key: value },
            "PLAY_QUEUED" => Command::PlayQueued(value as usize),
            "OUTPUT" => {
                let id = u32::try_from(value).map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
                session(|s| { s.player.select_output(id); Ok(()) })?;
                Command::Poll
            }
            "POLL" => Command::Poll,
            _ => return Err(io::Error::other(crate::i18n::tr("Неизвестная команда")).into()),
        };
        let mut ids = Vec::new();
        if !results.is_null() {
            ids.resize(results.len(env)?, 0);
            results.get_region(env, 0, &mut ids)?;
        }
        let (status, source, revision, available, level, output) = session(|player| {
            let status = player.apply_with_results(command, &ids)?;
            let source = match player.source() {
                Source::Library => -2, Source::Manual => -1, Source::List(id) => id as i32,
            };
            let level = if status.playing { player.player.level() } else { 0. };
            Ok((status, source, player.queue.revision as i32, player.library().len() as i32, level, player.player.output()))
        })?;
        Ok(env.new_object(
            jni_str!("ru/pereliv/blik/State"),
            jni_sig!("(IZZJJIZZIIIIFI)V"),
            &[JValue::Int(status.index as i32), JValue::Bool(status.playing),
              JValue::Bool(status.held),
              JValue::Long(status.position_ms), JValue::Long(status.duration_ms),
              JValue::Int(status.repeat as i32), JValue::Bool(status.shuffled),
              JValue::Bool(status.output_lost),
              JValue::Int(status.skipped.map_or(-1, |index| index as i32)), JValue::Int(source),
              JValue::Int(revision), JValue::Int(available), JValue::Float(level), JValue::Int(output as i32)],
        )?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_updates<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, action: JString<'a>, data: JByteArray<'a>,
) -> JString<'a> {
    env.with_env(|env| -> Result<_, Failure> {
        let action = action.try_to_string(env)?;
        let data = env.convert_byte_array(&data)?;
        let state = session(|s| s.updates(&action, &data))?;
        Ok(env.new_string(state)?)
    }).resolve::<ThrowRuntimeExAndDefault>()
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ru_pereliv_blik_Native_releaseRedirect<'a>(
    mut env: EnvUnowned<'a>, _: JObject<'a>, url: JString<'a>,
) -> bool {
    env.with_env(|env| -> Result<_, Failure> {
        Ok(super::updates::redirect(&url.try_to_string(env)?))
    }).resolve::<ThrowRuntimeExAndDefault>()
}
