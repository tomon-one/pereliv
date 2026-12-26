// Формат подписи и update.json совместимы с 0.1.1. Даже сохранённый ответ
// проверяется заново перед показом и загрузкой.
use super::{Session, profile};
use base64::{Engine, prelude::BASE64_STANDARD};
use time::{OffsetDateTime, format_description::well_known::Rfc3339};
use ring::signature::{ED25519, UnparsedPublicKey};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::io::{Error, Result};

const PUBLIC: &str = "3TGCdG7HzgJZmdrSsQROCTTOKcna3/Rdd16nzpwx90w=";
const VERSION: &str = concat!("pr-Блик.", env!("CARGO_PKG_VERSION"));
// Номер выпуска, отдельно от тестового packageId.
const BUILD: u32 = 8;
const FILE: &str = "update.json";
const DOWNLOAD: &str = "https://github.com/tomon-one/pereliv/releases/download/";
const LIMIT: usize = 1 << 20;

#[derive(Deserialize, Serialize)]
struct Release {
    version: String,
    url: String,
    size: u64,
    sha256: String,
    #[serde(default)]
    notes: String,
    #[serde(default)]
    level: String,
    #[serde(default)]
    release: u32,
    sig: String,
}

fn version(text: &str) -> Option<[u32; 4]> {
    let (stage, tail) = text.split_once('-')?;
    let mut parts = tail.rsplitn(4, '.');
    let mut numbers = [match stage { "b" => 0, "pr" => 1, "r" => 2, _ => return None }, 0, 0, 0];
    for part in numbers[1..].iter_mut().rev() {
        let s = parts.next()?;
        if !s.bytes().all(|c| c.is_ascii_digit()) { return None; }
        *part = s.parse().ok()?;
    }
    (!parts.next()?.is_empty()).then_some(numbers)
}

fn asset(url: &str) -> bool {
    let Some((tag, name)) = url.strip_prefix(DOWNLOAD).and_then(|v| v.split_once('/')) else { return false; };
    [tag, name].iter().all(|s| {
        let lower = s.to_ascii_lowercase();
        !matches!(*s, "" | "." | "..") && !s.contains(['/', '?', '#', '\\'])
            && !s.chars().any(|c| c.is_control() || c.is_whitespace())
            && !["%2e", "%2f", "%5c", "%00", "%25"].iter().any(|bad| lower.contains(bad))
    })
}

// По пути к файлу GitHub перенаправляет на выпуск, затем на временную ссылку CDN.
pub(super) fn redirect(url: &str) -> bool {
    asset(url) || ["https://release-assets.githubusercontent.com/", "https://objects.githubusercontent.com/"]
        .iter().any(|base| url.starts_with(base)) && !url.contains(['\\', '#'])
        && !url.chars().any(|c| c.is_control() || c.is_whitespace())
}

impl Release {
    fn message(&self) -> String {
        format!("pereliv-release-1\nversion={}\nurl={}\nsize={}\nsha256={}\nlevel={}\nrelease={}\nnotes={}\n",
            self.version, self.url, self.size, self.sha256, self.level, self.release, self.notes)
    }

    fn verify(&self, key: &[u8]) -> Result<()> {
        if self.version.len() > 128 || version(&self.version).is_none() || !asset(&self.url) || !(1..=1 << 30).contains(&self.size)
            || self.sha256.len() != 64 || !self.sha256.bytes().all(|v| v.is_ascii_hexdigit())
            || self.level.contains(['\n', '\r']) || self.version.contains(['\n', '\r']) {
            return Err(Error::other(crate::i18n::tr("Неверные данные выпуска")));
        }
        let signature = BASE64_STANDARD.decode(&self.sig).map_err(|_| Error::other(crate::i18n::tr("Некорректная подпись")))?;
        UnparsedPublicKey::new(&ED25519, key).verify(self.message().as_bytes(), &signature)
            .map_err(|_| Error::other(crate::i18n::tr("Подпись выпуска не совпала")))
    }
}

fn seconds(value: &Value) -> Option<i64> {
    Some(OffsetDateTime::parse(value.as_str()?, &Rfc3339).ok()?.unix_timestamp())
}

fn iso(seconds: i64) -> Value {
    OffsetDateTime::from_unix_timestamp(seconds).ok().and_then(|d| d.format(&Rfc3339).ok()).into()
}

fn interval(last: i64) -> i64 {
    loop {
        let span = fastrand::i64(720..=1380);
        if span.abs_diff(last) >= 30 { return span; }
    }
}

fn merge(data: &mut Value, news: &mut Option<Release>, now: i64, answer: Result<Option<Release>>) {
    data["checked"] = iso(now);
    data["reached"] = answer.is_ok().into();
    let Ok(fresh) = answer else {
        data["next"] = iso(now + 3600);
        return;
    };
    let span = interval(data["span"].as_i64().unwrap_or_default());
    data["span"] = span.into();
    data["next"] = iso(now + span * 60);
    if let Some(new) = fresh
        && version(&new.version) > version(VERSION)
        && news.as_ref().is_none_or(|old| version(&new.version) >= version(&old.version)) {
        *news = Some(new);
    }
    if news.is_none() {
        data["since"] = Value::Null;
    } else if seconds(&data["since"]).is_none() || data["sinceBuild"].as_u64() != Some(BUILD.into()) {
        data["since"] = iso(now);
        data["sinceBuild"] = BUILD.into();
    }
}

impl Session {
    // Только по событию или срабатыванию одного таймера. Сеть и UI получают
    // разные поля, параметры прокси не входят в update.json.
    pub(super) fn updates(&self, action: &str, body: &[u8]) -> Result<String> {
        let net = self.network()?;
        if !net.online { return Err(Error::other(crate::i18n::tr("Интернет отключён"))); }
        if action == "request" {
            let platform = if cfg!(target_os = "android") { "android" } else { "linux" };
            return Ok(json!({
                "url": format!("https://github.com/tomon-one/pereliv/releases/latest/download/latest-{platform}.json"),
                "proxy": net.proxy_for("https", "github.com")?
            }).to_string());
        }
        let dir = &self.profile.as_ref().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?.dir;
        if std::fs::metadata(dir.join(FILE)).is_ok_and(|f| f.len() > (LIMIT * 2) as u64) {
            return Err(Error::other(crate::i18n::tr("Слишком большой файл update.json")));
        }
        let mut data = profile::read(dir, FILE, json!({}))?;
        let key = BASE64_STANDARD.decode(PUBLIC).map_err(Error::other)?;
        let old = data["news"].take();
        let mut news = serde_json::from_value::<Release>(old).ok()
            .filter(|n| version(&n.version) > version(VERSION) && n.verify(&key).is_ok());
        let now = OffsetDateTime::now_utc().unix_timestamp();
        let mut failure = None;
        let mut write = true;
        match action {
            "state" => write = false,
            "auto" | "manual" => {
                let auto = action == "auto";
                write = data["auto"] != auto;
                data["auto"] = auto.into();
            }
            "seen" | "closed" | "shown" => {
                let Some(n) = &news else { return Err(Error::other(crate::i18n::tr("Нет нового выпуска"))); };
                write = data[action] != n.version;
                data[action] = json!(n.version);
            }
            "ok" | "missing" | "failed" => {
                let answer = match action {
                    "missing" => Ok(None),
                    "failed" => Err(Error::other(crate::i18n::tr("Не удалось проверить обновления"))),
                    _ if body.len() > LIMIT => Err(Error::other(crate::i18n::tr("Слишком большой ответ"))),
                    _ => serde_json::from_slice::<Release>(body)
                        .map_err(|_| Error::other(crate::i18n::tr("Не удалось прочитать данные выпуска")))
                        .and_then(|n| { n.verify(&key)?; Ok(Some(n)) }),
                };
                failure = answer.as_ref().err().map(|e| e.to_string());
                merge(&mut data, &mut news, now, answer);
            }
            _ => return Err(Error::other(crate::i18n::tr("Неизвестная команда обновления"))),
        }
        if write {
            data["news"] = serde_json::to_value(&news)?;
            profile::save(dir, FILE, &data)?;
        }
        let next = seconds(&data["next"]).unwrap_or(0);
        let mut result = json!({
            "auto": data.get("auto").is_none_or(|v| v == true),
            "delay": (next - now).clamp(0, 23 * 3600),
            "checked": seconds(&data["checked"]), "reached": data["reached"] != false,
            "error": failure, "version": VERSION,
        });
        if let Some(n) = news {
            let urgent = n.level == "срочное";
            let pile = n.release >= BUILD + 5 && data["sinceBuild"] == BUILD
                && seconds(&data["since"]).is_some_and(|t| now - t >= 14 * 86400);
            result["mark"] = (data["seen"] != n.version).into();
            result["ring"] = (urgent && data["shown"] != n.version).into();
            result["strip"] = ((urgent || n.level == "важное" || pile) && data["closed"] != n.version).into();
            // Не удерживаем весь ответ GitHub и подпись в окне или службе.
            result["news"] = json!({"version": n.version, "notes": n.notes.chars().take(1024).collect::<String>()});
            #[cfg(target_os = "linux")]
            if n.version.starts_with("r-") {
                result["news"]["url"] = n.url.into();
                result["news"]["size"] = n.size.into();
                result["news"]["sha256"] = n.sha256.into();
            }
        }
        Ok(result.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::signature::{Ed25519KeyPair, KeyPair};

    fn sample() -> Release {
        Release {
            version: "r-Арфа.1.0.0".into(),
            url: format!("{DOWNLOAD}r-%D0%90.1.0.0/Pereliv.AppImage"),
            size: 77, sha256: "ab".repeat(32), level: "важное".into(),
            release: 8, notes: "Первая строка\nВторая строка".into(), sig: String::new(),
        }
    }

    #[test]
    fn release_signature_covers_every_field() {
        let pair = Ed25519KeyPair::from_seed_unchecked(&[42; 32]).unwrap();
        let key = pair.public_key().as_ref();
        let mut n = sample();
        n.sig = BASE64_STANDARD.encode(pair.sign(n.message().as_bytes()).as_ref());
        assert!(n.verify(key).is_ok());
        assert!(n.verify(&BASE64_STANDARD.decode(PUBLIC).unwrap()).is_err());
        for field in ["version", "url", "size", "sha256", "level", "release", "notes", "sig"] {
            let mut json = json!(n);
            json[field] = match field {
                "size" | "release" => json!(100),
                "sha256" => json!("01".repeat(32)),
                "version" => json!("r-Арфа.1.0.1"),
                _ => json!(format!("{}x", json[field].as_str().unwrap())),
            };
            assert!(serde_json::from_value::<Release>(json).unwrap().verify(key).is_err(), "{field}");
        }
    }

    #[test]
    fn downloads_and_redirects_have_distinct_allowlists() {
        assert!(asset(&sample().url));
        let cdn = "https://release-assets.githubusercontent.com/asset?token=short";
        assert!(redirect(cdn) && !asset(cdn));
        for url in ["http://github.com/tomon-one/pereliv/releases/download/v/image",
                    "https://github.com/other/project/releases/download/v/image",
                    "https://release-assets.githubusercontent.com.bad.example/asset",
                    "https://objects.githubusercontent.com@bad.example/asset"] {
            assert!(!redirect(url));
        }
        for tail in ["v/", "v/file/extra", "v/%2e%2e", "../file", "v/a%2Fb", "v/file#fragment", "v/a?wrong"] {
            assert!(!redirect(&format!("{DOWNLOAD}{tail}")));
        }
    }

    #[test]
    fn saved_update_times_remain_compatible() {
        assert_eq!(seconds(&json!("1970-01-01T07:00:00.945+07:00")), Some(0));
        assert_eq!(iso(0), json!("1970-01-01T00:00:00Z"));
        assert_eq!(seconds(&iso(1_800_000_000)), Some(1_800_000_000));
        assert_eq!(seconds(&json!("bad")), None);
        assert!(iso(i64::MAX).is_null());
    }

    #[test]
    fn next_check_retains_newer_signed_release_and_user_choice() {
        let mut data = json!({"auto":false, "span":800});
        let mut news = None;
        let now = 1_800_000_000;
        merge(&mut data, &mut news, now, Ok(Some(sample())));
        let span = data["span"].as_i64().unwrap();
        assert!((720..=1380).contains(&span) && span.abs_diff(800) >= 30);
        assert_eq!(seconds(&data["next"]), Some(now + span * 60));
        let mut older = sample();
        older.version = "pr-Луч.0.3.0".into();
        merge(&mut data, &mut news, now + 1, Ok(Some(older)));
        merge(&mut data, &mut news, now + 2, Ok(None));
        merge(&mut data, &mut news, now + 3, Err(Error::other("сбой")));
        assert_eq!(news.unwrap().version, sample().version);
        assert_eq!(seconds(&data["since"]), Some(now));
        assert_eq!(seconds(&data["next"]), Some(now + 3603));
        assert_eq!(data["reached"], false);
        assert_eq!(data["auto"], false);
    }
}
