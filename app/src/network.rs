//! Профиль хранит выбор пользователя. Сетевые действия проверяют доступ перед запросом.
use super::{Profile, Session};
use std::io::{Error, Result};

#[derive(PartialEq, Eq, serde::Serialize)]
pub struct Network<'a> {
    pub(super) online: bool,
    pub(super) apple: bool,
    pub(super) shops: bool,
    pub(super) proxy: &'a str,
}

#[derive(serde::Serialize)]
pub struct Proxy {
    pub host: String,
    pub port: u16,
    // Только из окружения Linux. Не сохранять в профиле и не выводить в журнал.
    pub credentials: Option<String>,
}

impl Session {
    pub fn network(&self) -> Result<Network<'_>> {
        Ok(self.profile.as_ref().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?.network())
    }

    pub(super) fn set_network(&mut self, settings: Network<'_>) -> Result<()> {
        self.profile.as_mut().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?.set_network(settings)
    }
}

impl Profile {
    fn network(&self) -> Network<'_> {
        // Отсутствие поля допустимо в старом профиле. Неверный тип не даёт разрешения.
        let enabled = |key| self.state.get(key).is_none_or(|value| value == true);
        Network {
            online: enabled("netOn"), apple: enabled("askApple"),
            shops: self.state["showShops"] == true,
            proxy: self.state["proxy"].as_str().unwrap_or_default().trim(),
        }
    }

    fn set_network(&mut self, mut next: Network<'_>) -> Result<()> {
        next.proxy = next.proxy.trim();
        let old = self.network();
        if !next.proxy.is_empty() && let Err(error) = Proxy::parse(next.proxy, false) {
            if next.online { return Err(error); }
            // Отключение должно работать даже при испорченном адресе.
            if !old.online { return Ok(()); }
            return self.preferences([("netOn", false.into())]);
        }
        if next == old { return Ok(()); }
        self.preferences([
            ("netOn", next.online.into()), ("askApple", next.apple.into()),
            ("showShops", next.shops.into()), ("proxy", next.proxy.into()),
        ])
    }
}

impl Network<'_> {
    pub fn apple(&self) -> bool { self.online && self.apple }
    pub fn shops(&self) -> bool { self.online && self.shops }

    /// None означает прямое соединение. При ошибке нельзя повторять запрос без прокси.
    pub fn proxy_for(&self, scheme: &str, host: &str) -> Result<Option<Proxy>> {
        if !self.online { return Err(Error::other(crate::i18n::tr("Интернет отключён"))); }
        if !matches!(scheme, "http" | "https") || host.is_empty() {
            return Err(Error::other(crate::i18n::tr("Нужен адрес HTTP или HTTPS")));
        }
        if !self.proxy.is_empty() { return Proxy::parse(self.proxy, false).map(Some); }
        #[cfg(target_os = "linux")]
        return system_proxy(scheme, host, |key| std::env::var_os(key).map(|s| {
            s.into_string().unwrap_or_else(|s| s.to_string_lossy().into_owned())
        }));
        #[cfg(not(target_os = "linux"))]
        Ok(None)
    }
}

#[cfg(target_os = "linux")]
fn system_proxy(scheme: &str, host: &str, env: impl Fn(&str) -> Option<String>) -> Result<Option<Proxy>> {
    let names = if scheme == "https" { ["https_proxy", "HTTPS_PROXY"] } else { ["http_proxy", "HTTP_PROXY"] };
    let Some((name, value)) = names.into_iter().chain(["all_proxy", "ALL_PROXY"])
        .find_map(|key| env(key).filter(|s| !s.is_empty()).map(|value| (key, value)))
        else { return Ok(None); };
    let proxy = Proxy::parse(value.trim(), true).map_err(|why| Error::other(format!("{name}: {why}")))?;
    if let Some(exceptions) = env("no_proxy").or_else(|| env("NO_PROXY")) {
        let host = host.trim_matches(['[', ']']).to_ascii_lowercase();
        for entry in exceptions.split(',') {
            let rule = entry.trim().trim_start_matches('.').trim_matches(['[', ']']).to_ascii_lowercase();
            if rule == "*" || host == rule || (!rule.is_empty() && host.strip_suffix(&rule).is_some_and(|s| s.ends_with('.'))) {
                return Ok(None);
            }
        }
    }
    Ok(Some(proxy))
}

impl Proxy {
    fn parse(value: &str, system: bool) -> Result<Self> {
        let address = match value.split_once("://") {
            Some((scheme, rest)) if scheme.eq_ignore_ascii_case("http") => rest,
            Some(_) => return Err(Error::other(crate::i18n::tr("Поддерживается только HTTP-прокси"))),
            None => value,
        };
        let address = address.strip_suffix('/').unwrap_or(address);
        let invalid = || Error::other(crate::i18n::tr("Укажи прокси в формате http://адрес:порт"));
        if address.contains(['/', '?', '#', '\\']) || address.chars().any(|c| c.is_control() || c.is_whitespace()) {
            return Err(invalid());
        }
        let (credentials, endpoint) = match address.split_once('@') {
            Some((auth, rest)) if system && !auth.is_empty() => (Some(auth.to_owned()), rest),
            Some(_) => return Err(Error::other(crate::i18n::tr("Укажи адрес без логина и пароля"))),
            None => (None, address),
        };
        let (host, port) = endpoint.rsplit_once(':').ok_or_else(invalid)?;
        let host = if let Some(ip) = host.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
            ip.parse::<std::net::Ipv6Addr>().map_err(|_| invalid())?;
            ip
        } else {
            if host.strip_suffix('.').unwrap_or(host).split('.').any(|label| label.is_empty() || label.starts_with('-')
                || label.ends_with('-') || !label.chars().all(|c| c.is_alphanumeric() || matches!(c, '-' | '_'))) {
                return Err(invalid());
            }
            host
        };
        let port = port.parse::<u16>().ok().filter(|&p| p != 0 && !port.starts_with('+'))
            .ok_or_else(|| Error::other(crate::i18n::tr("Порт должен быть от 1 до 65535")))?;
        Ok(Self { host: host.into(), port, credentials })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::{fs, os::unix::fs::MetadataExt};

    #[test]
    fn offline_settings_survive_reopen_and_failed_write() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("network-{}", fastrand::u64(..)));
        fs::create_dir(&dir)?;
        let file = dir.join("state.json");
        let mut data = Profile::open(&dir)?;
        assert!(data.network().apple() && !data.network().shops());
        data.state = json!({"netOn":"да","askApple":null,"queueSlot":1,"other":[42]});
        assert!(!data.network().online && !data.network().apple);
        let before = data.state.clone();
        let settings = |online| Network { online, apple: true, shops: true, proxy: " 127.0.0.1:8080 " };
        fs::create_dir(&file)?;
        assert!(data.set_network(settings(true)).is_err());
        assert_eq!(data.state, before);
        fs::remove_dir(&file)?;
        data.set_network(settings(true))?;
        data.set_network(settings(false))?;
        drop(data);
        let mut data = Profile::open(&dir)?;
        let net = data.network();
        assert!(net.apple && net.shops && !net.apple() && !net.shops());
        assert!(net.proxy_for("https", "catalog.invalid").is_err());
        assert_eq!(net.proxy, "127.0.0.1:8080");
        assert_eq!(data.state["other"], json!([42]));
        assert_eq!(data.state["queueSlot"], 1);
        let inode = fs::metadata(&file)?.ino();
        data.set_network(settings(false))?;
        assert!(data.set_network(Network { proxy: "https://x:80", ..settings(true) }).is_err());
        assert_eq!(fs::metadata(&file)?.ino(), inode);
        data.set_network(settings(true))?;
        assert!(data.network().apple() && data.network().shops());
        data.state["proxy"] = json!("socks5://host:123");
        assert!(data.network().proxy_for("https", "catalog.invalid").is_err());
        data.set_network(Network { proxy: "socks5://host:123", ..settings(false) })?;
        assert!(!data.network().online);
        drop(data);
        fs::remove_dir_all(dir)
    }

    #[test]
    fn proxy_address_requires_http_and_explicit_port() -> Result<()> {
        for value in ["socks5://h:80", "https://h:443", "http://", "h", "http://h:0", "h:65536",
                      "h:+1", "h:1/path", "h:80?x", "a@b:80", ":80", "a b:80", "::1:80", "h:1\n:80"] {
            assert!(Proxy::parse(value, false).is_err(), "{value}");
        }
        let v6 = Proxy::parse("HTTP://[::1]:65535/", false)?;
        assert_eq!((v6.host.as_str(), v6.port), ("::1", 65535));
        Ok(())
    }

    #[test]
    fn manual_proxy_routes_to_loopback_only_when_enabled() -> Result<()> {
        use std::io::{Read, Write};
        use std::net::{TcpListener, TcpStream};
        let server = TcpListener::bind(("127.0.0.1", 0))?;
        let address = format!("http://{}", server.local_addr()?);
        let mut net = Network { online: false, apple: true, shops: false, proxy: &address };
        assert!(net.proxy_for("http", "catalog.invalid").is_err());
        net.online = true;
        let route = net.proxy_for("http", "catalog.invalid")?.unwrap();
        let mut sender = TcpStream::connect((route.host.as_str(), route.port))?;
        let (mut receiver, _) = server.accept()?;
        let request = b"GET http://catalog.invalid/ HTTP/1.1\r\nHost: catalog.invalid\r\n\r\n";
        sender.write_all(request)?;
        let mut seen = [0; 128];
        receiver.read_exact(&mut seen[..request.len()])?;
        assert_eq!(&seen[..request.len()], request);
        Ok(())
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn system_route_obeys_scheme_and_domain_boundaries() -> Result<()> {
        let env = |name: &str| match name {
            "https_proxy" => Some("http://p.invalid:3128".to_owned()),
            "ALL_PROXY" => Some("socks5://h:1080".to_owned()),
            "NO_PROXY" => Some("local.invalid, .test.invalid, [::1]".to_owned()),
            _ => None,
        };
        assert!(system_proxy("http", "x.invalid", env).is_err());
        for host in ["local.invalid", "sub.TEST.invalid", "::1"] {
            assert!(system_proxy("https", host, env)?.is_none());
        }
        let route = system_proxy("https", "notlocal.invalid", env)?.unwrap();
        assert_eq!((route.host.as_str(), route.port), ("p.invalid", 3128));
        assert!(system_proxy("https", "x.invalid", |_| None)?.is_none());
        let all = system_proxy("https", "x.invalid", |key| (key == "all_proxy").then(|| "h:1234".into()))?;
        assert_eq!(all.unwrap().port, 1234);
        Ok(())
    }
}
