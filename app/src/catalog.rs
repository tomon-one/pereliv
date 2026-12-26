//! Один поиск для меню трека и редактора. HTTPS выполняют системные клиенты.
use super::{Network, Proxy};
use serde::Serialize;
use serde_json::Value;
use std::collections::HashSet;
use std::fmt::Write;
use std::io::{Error, Result};

#[derive(Serialize)]
pub(super) struct Request {
    url: String,
    proxy: Option<Proxy>,
}

impl super::Session {
    pub(super) fn catalog_requests(&self, artist: &str, title: &str, shop: bool) -> Result<[Option<Request>; 2]> {
        let requests = self.network()?.search(artist, title, shop)?;
        if let Some(data) = &self.profile {
            for request in requests.iter().flatten() { data.note(crate::i18n::tr("Поиск по каталогу"), true, Some(&request.url)); }
        }
        Ok(requests)
    }
}

impl Network<'_> {
    fn request(&self, host: &str, path: &str) -> Result<Request> {
        Ok(Request { proxy: self.proxy_for("https", host)?, url: format!("https://{host}{path}") })
    }

    pub(super) fn search(&self, artist: &str, title: &str, shop: bool) -> Result<[Option<Request>; 2]> {
        self.check_access(shop)?;
        let words = format!("{} {}", artist.trim(), title.trim());
        let words = words.trim();
        if words.is_empty() { return Err(Error::other(crate::i18n::tr("Укажи название или исполнителя"))); }
        if words.len() > 2048 { return Err(Error::other(crate::i18n::tr("Слишком длинный запрос"))); }
        let mut query = String::with_capacity(words.len());
        for b in words.bytes() {
            match b {
                b'a'..=b'z' | b'A'..=b'Z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => query.push(b as char),
                _ => write!(query, "%{b:02X}").unwrap(),
            }
        }
        Ok([
            self.apple().then(|| self.request("itunes.apple.com", &format!("/search?term={query}&entity=song&limit=5"))).transpose()?,
            Some(self.request("api.deezer.com", &format!("/search?q={query}&limit=5"))?),
        ])
    }

    fn check_access(&self, shop: bool) -> Result<()> {
        if !self.online { return Err(Error::other(crate::i18n::tr("Интернет отключён в настройках"))); }
        if shop && !self.shops() { return Err(Error::other(crate::i18n::tr("Ссылки на покупку отключены"))); }
        Ok(())
    }

    pub(super) fn album(&self, id: u64) -> Result<Request> {
        if id == 0 { return Err(Error::other(crate::i18n::tr("Нет номера альбома"))); }
        self.request("api.deezer.com", &format!("/album/{id}"))
    }

    pub(super) fn image(&self, url: &str) -> Result<Request> {
        let (host, path) = https(url).filter(|(h, _)| image_host(h, false) || self.apple() && image_host(h, true))
            .ok_or_else(|| Error::other(crate::i18n::tr("Адрес обложки недоступен")))?;
        self.request(host, path)
    }

    // Вне режима покупки страница доступна только при включённом пункте меню.
    pub(super) fn results(&self, artist: &str, title: &str, shop: bool, a: &[u8], d: &[u8]) -> Result<String> {
        self.check_access(shop)?;
        let apple = self.apple().then(|| parse(a, "results")).flatten();
        let deezer = parse(d, "data");
        if apple.is_none() && deezer.is_none() {
            return Err(Error::other(crate::i18n::tr("Каталоги не ответили. Проверь подключение и прокси")));
        }
        let mut a = apple.iter().flatten().filter_map(|row| hit(row, true, self.shops(), shop));
        let mut d = deezer.iter().flatten().filter_map(|row| hit(row, false, self.shops(), shop));
        let mut found = Vec::with_capacity(5);
        while found.len() < 5 {
            let before = found.len();
            found.extend(a.next());
            if found.len() < 5 { found.extend(d.next()); }
            if before == found.len() { break; }
        }
        if !shop {
            let remixes = !found.is_empty() && found.iter().all(|f| remix(&f.title.to_lowercase()))
                && !remix(&title.to_lowercase());
            return Ok(serde_json::to_string(&Results { rows: found, remixes })?);
        }
        let artist = artist.to_lowercase();
        let title = title.to_lowercase();
        let artist = words(&artist);
        let title = words(&title);
        found.iter().find_map(|f| {
            let page = f.page?;
            let name = f.title.to_lowercase();
            if remix(&name) || !matches(&name, &title, 7) || !matches(&f.artist.to_lowercase(), &artist, 5) {
                return None;
            }
            Some(page.to_owned())
        }).ok_or_else(|| Error::other(crate::i18n::tr("В каталогах трек не нашёлся")))
    }
}

#[cfg(target_os = "linux")]
fn first_artist(name: &str) -> String {
    let lower = name.to_lowercase();
    let end = [";", ",", "&", " feat. ", " feat ", " ft. ", " ft "]
        .iter().filter_map(|s| lower.find(s)).min().unwrap_or(lower.len());
    lower[..end].trim().to_owned()
}

#[cfg(target_os = "linux")]
fn bare(name: &str) -> &str {
    let head = name.split(['(', '[']).next().unwrap_or_default().trim();
    if head.is_empty() { name.trim() } else { head }
}

#[cfg(target_os = "linux")]
impl Network<'_> {
    pub(super) fn discord_search(&self, artist: &str, title: &str) -> Result<Request> {
        // У карточки нет обязательного для обложек iTunes значка магазина.
        let net = Network { apple: false, ..*self };
        let [_, deezer] = net.search(&first_artist(artist), bare(title), false)?;
        deezer.ok_or_else(|| Error::other(crate::i18n::tr("Deezer недоступен")))
    }
}

#[cfg(target_os = "linux")]
pub(super) fn discord_cover(artist: &str, title: &str, album: &str, data: &[u8]) -> Result<String> {
    let rows = parse(data, "data").ok_or_else(|| Error::other(crate::i18n::tr("Некорректный ответ Deezer")))?;
    let plain = |s: &str| bare(s).to_lowercase().chars().filter(|c| c.is_alphanumeric()).collect::<String>();
    let artist = plain(&first_artist(artist));
    let title = plain(title);
    let album = plain(album);
    let mut best = String::new();
    let mut score = 0;
    for row in rows.iter().take(5) {
        let Some(f) = hit(row, false, false, false) else { continue };
        let Some(url) = f.cover else { continue };
        if artist.is_empty() || plain(&first_artist(f.artist)) != artist { continue; }
        let name = plain(f.album.unwrap_or_default());
        let same_album = !album.is_empty() && matches!(name.strip_prefix(&album), Some("" | "single" | "ep"));
        let same_title = !title.is_empty() && plain(f.title) == title;
        let rank = 2 * u8::from(same_album) + u8::from(same_title);
        if rank > score {
            score = rank;
            best = url;
            if rank == 3 { break; }
        }
    }
    Ok(best)
}

fn parse(body: &[u8], field: &str) -> Option<Vec<Value>> {
    if body.is_empty() || body.len() > 512 * 1024 { return None; }
    let mut json: Value = serde_json::from_slice(body).ok()?;
    match json.get_mut(field)?.take() {
        Value::Array(rows) => Some(rows),
        _ => None,
    }
}

fn https(url: &str) -> Option<(&str, &str)> {
    if url.len() > 4096 || url.contains('\\') || url.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return None;
    }
    let rest = url.strip_prefix("https://")?;
    Some(rest.split_at(rest.find('/')?))
}

fn image_host(host: &str, apple: bool) -> bool {
    if apple {
        host.strip_suffix(".mzstatic.com").is_some_and(|sub| !sub.is_empty()
            && sub.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-'))
    } else {
        matches!(host, "cdn-images.dzcdn.net" | "cdn-images.deezer.com" | "e-cdns-images.dzcdn.net" | "api.deezer.com")
    }
}

#[derive(Serialize)]
struct Results<'a> {
    rows: Vec<Hit<'a>>,
    remixes: bool,
}

#[derive(Serialize)]
struct Hit<'a> {
    source: &'static str,
    title: &'a str,
    artist: &'a str,
    album: Option<&'a str>,
    year: Option<&'a str>,
    album_id: Option<u64>,
    seconds: Option<u32>,
    thumb: Option<&'a str>,
    cover: Option<String>,
    page: Option<&'a str>,
}

fn text(v: &Value) -> Option<&str> {
    v.as_str().map(str::trim).filter(|s| !s.is_empty() && s.len() <= 4096 && !s.contains('\0'))
}

fn year(date: &Value) -> Option<&str> {
    date.as_str()?.get(..4).filter(|y| y.bytes().all(|b| b.is_ascii_digit()))
}

pub(super) fn album_year(body: &[u8]) -> Option<String> {
    let json: Value = serde_json::from_slice(body).ok()?;
    year(&json["release_date"]).map(str::to_owned)
}

fn hit(row: &Value, apple: bool, shops: bool, page_only: bool) -> Option<Hit<'_>> {
    let album = &row["album"];
    let art = |s| text(s).filter(|url| https(url).is_some_and(|(host, _)| image_host(host, apple)));
    let thumb = if page_only { None } else { art(if apple { &row["artworkUrl100"] } else { &album["cover_small"] }) };
    let page = text(&row[if apple { "trackViewUrl" } else { "link" }]);
    let duration = if apple { row["trackTimeMillis"].as_f64().map(|n| n / 1000.) } else { row["duration"].as_f64() };
    Some(Hit {
        source: if apple { "Apple Music" } else { "Deezer" },
        title: text(&row[if apple { "trackName" } else { "title" }])?,
        artist: text(if apple { &row["artistName"] } else { &row["artist"]["name"] })?,
        album: text(if apple { &row["collectionName"] } else { &album["title"] }),
        year: if apple { year(&row["releaseDate"]) } else { None },
        album_id: if apple { None } else { album["id"].as_u64().filter(|&id| id > 0) },
        seconds: duration.filter(|n| (0.0..=u32::MAX as f64).contains(n)).map(|n| n.round() as u32),
        thumb,
        cover: if page_only { None } else if apple { thumb.map(|s| s.replacen("100x100bb", "1000x1000bb", 1)) }
               else { art(&album["cover_xl"]).map(str::to_owned) },
        page: page.filter(|url| shops && https(url).is_some_and(|(host, _)| {
            if apple { matches!(host, "music.apple.com" | "itunes.apple.com") }
            else { matches!(host, "www.deezer.com" | "deezer.com") }
        })),
    })
}

fn words(s: &str) -> HashSet<&str> {
    s.split(|c: char| !c.is_alphanumeric()).filter(|w| w.chars().nth(1).is_some()
        && !matches!(*w, "feat" | "ft" | "the" | "official" | "video" | "audio" | "lyrics")).collect()
}

fn matches(candidate: &str, input: &HashSet<&str>, tenths: usize) -> bool {
    let want = words(candidate);
    !want.is_empty() && want.intersection(input).count() * 10 >= want.len() * tenths
}

fn remix(title: &str) -> bool {
    let mut sped = false;
    for w in title.split(|c: char| !c.is_alphanumeric() && c != '_').filter(|w| !w.is_empty()) {
        if matches!(w, "remix" | "mix" | "edit" | "rework" | "bootleg" | "live" | "cover" | "slowed")
            || sped && w == "up" { return true; }
        sped = w == "sped";
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn net() -> Network<'static> {
        Network { online: true, apple: true, shops: true, proxy: "127.0.0.1:8000" }
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn discord_prefers_album_and_never_uses_another_artist() -> Result<()> {
        let mut network = net();
        let query = network.discord_search("Группа feat. Гость", "One (Single)")?;
        assert!(query.url.starts_with("https://api.deezer.com/search?q="));
        assert!(query.url.ends_with("%20One&limit=5"));
        network.online = false;
        assert!(network.discord_search("Группа", "One").is_err());
        let row = |artist, title, album, key| json!({"title":title,"artist":{"name":artist},
            "album":{"title":album,"cover_xl":format!("https://cdn-images.dzcdn.net/{key}")}});
        let rows = json!({"data":[row("Band Tribute","One","Album","other"),row("Band","One","Best Of","song"),
            row("Band","Two","Album","album"),row("Band","One","Another","exact")]}).to_string();
        let pick = |artist, album| discord_cover(artist, "One", album, rows.as_bytes());
        assert!(pick("Band;Guest", "Album (Remastered)")?.ends_with("/album"));
        assert!(pick("Band", "Another")?.ends_with("/exact"));
        assert!(pick("Band", "")?.ends_with("/song"));
        assert!(pick("Unknown", "Album")?.is_empty());
        assert!(discord_cover("Band", "One", "Album", b"{}").is_err());
        Ok(())
    }

    #[test]
    fn search_encodes_once_and_checks_each_permission() -> Result<()> {
        let mut n = net();
        let [a, d] = n.search(" Я & ", "+#", true)?;
        assert_eq!(a.unwrap().url, "https://itunes.apple.com/search?term=%D0%AF%20%26%20%2B%23&entity=song&limit=5");
        let d = d.unwrap();
        assert_eq!(d.url, "https://api.deezer.com/search?q=%D0%AF%20%26%20%2B%23&limit=5");
        assert_eq!(d.proxy.unwrap().port, 8000);
        n.apple = false;
        n.shops = false;
        assert!(n.search("a", "b", true).is_err());
        assert!(n.search("a", "b", false)?[0].is_none());
        assert!(n.search("", " ", false).is_err());
        assert!(n.image("https://is1-ssl.mzstatic.com/a.jpg").is_err());
        assert!(n.image("https://cdn-images.dzcdn.net/a.jpg").is_ok());
        n.online = false;
        assert!(n.search("a", "b", false).is_err());
        assert!(n.album(100).is_err());
        assert!(n.image("https://cdn-images.dzcdn.net/a.jpg").is_err());
        assert!(n.results("a", "b", false, b"", br#"{"data":[]}"#).is_err());
        Ok(())
    }

    #[test]
    fn mixed_results_reject_bad_rows_and_preserve_order() -> Result<()> {
        let a = json!({"trackName":"Bad Boy (Remix)", "artistName":"Cascada", "collectionName":"Test",
            "releaseDate":"2022-05-27","trackTimeMillis":235501,"trackViewUrl":"https://music.apple.com/test",
            "artworkUrl100":"https://is1-ssl.mzstatic.com/art/100x100bb.jpg"});
        let d = json!({"title":"Bad Boy","artist":{"name":"Cascada"},"album":{"title":"Bad Boy","id":123,
            "cover_xl":"https://cdn-images.dzcdn.net/xl.jpg"},"duration":185,"link":"https://www.deezer.com/track/1"});
        let a = json!({"results":[1,{},a,a,a]}).to_string();
        let d = json!({"data":[null,{"title":"no artist"},d,d,d]}).to_string();
        let get = |n: Network| n.results("CASCADA", "Bad Boy Official Video", false, a.as_bytes(), d.as_bytes());
        let result: Value = serde_json::from_str(&get(net())?)?;
        assert_eq!(result["remixes"], false);
        let rows = &result["rows"];
        assert_eq!(rows.as_array().unwrap().len(), 5);
        assert_eq!(rows[0], rows[2]);
        assert_eq!(rows[0], rows[4]);
        assert_eq!(rows[1], rows[3]);
        assert_eq!(rows[0]["year"], "2022");
        assert_eq!(rows[0]["seconds"], 236);
        assert_eq!(rows[0]["cover"], "https://is1-ssl.mzstatic.com/art/1000x1000bb.jpg");
        assert_eq!(rows[1]["album_id"], 123);
        assert_eq!(rows[1]["seconds"], 185);
        assert_eq!(net().album(123)?.url, "https://api.deezer.com/album/123");
        assert_eq!(album_year(br#"{"release_date":"2006-02-03"}"#).as_deref(), Some("2006"));
        assert_eq!(album_year(br#"{"release_date":"oops"}"#), None);
        let hidden = get(Network { apple: false, shops: false, ..net() })?;
        assert!(!hidden.contains("Apple") && !hidden.contains("www.deezer.com"));
        assert_eq!(net().results("Cascada", "Bad Boy", true, a.as_bytes(), d.as_bytes())?, "https://www.deezer.com/track/1");
        assert!(net().results("Other", "Bad Boy", true, a.as_bytes(), d.as_bytes()).is_err());
        Ok(())
    }

    #[test]
    fn only_unrequested_remixes_need_a_hint() -> Result<()> {
        let reply = br#"{"results":[{"trackName":"Test (Live)","artistName":"Band"},
            {"trackName":"Test REMIX","artistName":"Band"}]}"#;
        for (query, expected) in [("Test", true), ("Test Remix", false), ("Test LIVE", false)] {
            let result: Value = serde_json::from_str(&net().results("Mix", query, false, reply, b"")?)?;
            assert_eq!(result["remixes"], expected);
            assert_eq!(result["rows"].as_array().unwrap().len(), 2);
        }
        Ok(())
    }

    #[test]
    fn missing_answers_differ_from_empty_results() -> Result<()> {
        let empty: Value = serde_json::from_str(&net().results("", "", false, b"broken", br#"{"data":[]}"#)?)?;
        assert_eq!(empty, json!({"rows":[], "remixes":false}));
        for bad in [b"".as_slice(), b"broken", br#"{"error":1}"#, br#"{"results":false}"#] {
            assert!(net().results("", "", false, bad, b"").is_err());
        }
        let d = br#"{"data":[{"title":"A","artist":{"name":"B"},"duration":[],"album":{"id":"3"}}]}"#;
        let result: Value = serde_json::from_str(&net().results("", "", false, b"?", d)?)?;
        let rows = &result["rows"];
        assert!(rows[0]["seconds"].is_null() && rows[0]["album_id"].is_null());
        Ok(())
    }

    #[test]
    fn only_a_matching_track_and_trusted_links_can_leave_the_player() -> Result<()> {
        for url in ["file:///tmp/x", "http://music.apple.com/a", "https://music.apple.com.evil/a",
                    "https://music.apple.com@evil/a", "https://music.apple.com\\@evil/a",
                    "https://www.deezer.com/a", "https://music.apple.com/\na"] {
            let a = json!({"results":[{"trackName":"Зима","artistName":"Песня","trackViewUrl":url}]}).to_string();
            assert!(net().results("песня", "зима", true, a.as_bytes(), b"").is_err());
        }
        let a = json!({"results":[{"trackName":"Зима","artistName":"Песня","trackViewUrl":"https://music.apple.com/a"}]}).to_string();
        assert_eq!(net().results("песня", "зима", true, a.as_bytes(), b"")?, "https://music.apple.com/a");
        assert!(net().image("https://evil@is1-ssl.mzstatic.com/a").is_err());
        assert!(net().image("https://127.0.0.1/a").is_err());
        for v in ["(mix)", "live", "sped up", "rework", "slowed"] { assert!(remix(v)); }
        assert!(!remix("delivery"));
        Ok(())
    }
}
