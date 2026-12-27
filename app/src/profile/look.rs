use super::{carry::{BUILTIN, collected, save_collection, theme}, read, save};
use crate::{Session, seasons::{NAMES, calendar}};
use serde_json::{Value, json};
use std::io::{Error, Result};
use std::path::Path;

const PRESETS: &[&[u32]; BUILTIN.len()] = &[
    &[0x6fa8dc,0x8b7cf6], &[0xffb020], &[0x12b886], &[0x8b5cf6], &[0xf0476b], &[0x8e8e93],
    &[0xe6e6e6,0xa6a6a6,0x5c5c5c], &[0x12b886,0x4c9aff,0x8b5cf6],
    &[0x6b3fbe,0x7c3f92,0x8e5163,0x9c6a45], &[0xf58031,0xcb5985,0xa132d9],
];
const FESTIVE: &[&[u32]; NAMES.len()] = &[
    &[0x4fc3f7,0xb39ddb], &[0xff5c8a,0xc2185b], &[0xffb300,0xff7043], &[0xf06292,0xffd54f],
    &[0x00c853,0xffc400,0xff3d00], &[0x80deea,0xf48fb1], &[0x00e676,0x00b8d4],
    &[0xff7a1a,0x9b4dca], &[0x3f6fb5,0xc9934a],
];
const SLOPES: [&str; 7] = ["up","down","right","left","rise","fall","round"];
const TINTS: [&str; 4] = ["none","light","fair","strong"];

fn preset(name: &str, colors: &[u32]) -> Value {
    let seed = match name { "монохром" => 1, "Vice" | "Cloudless" => 2, _ => 0 };
    json!({"name":name, "colors":colors.iter().map(|c| c | 0xff000000).collect::<Vec<_>>(), "seedAt":seed})
}

// В дни пересечения собираются обе темы. Включается та, что началась позже.
fn season(year: i32, day: i32, names: &mut Vec<String>) -> Option<(usize, i32)> {
    let mut collect = |id: usize| {
        if !names.iter().any(|s| s == NAMES[id]) { names.push(NAMES[id].into()); }
    };
    if day <= 10 { collect(0); return Some((0,year-1)); }
    calendar(year).into_iter().enumerate()
        .filter(|(_, (a,b))| (*a..=*b).contains(&day))
        .inspect(|(id,_)| collect(*id))
        .max_by_key(|(_, (a,_))| *a).map(|(id,_)| (id,year))
}

fn wear(dir: &Path, data: &mut Value, names: &mut Vec<String>, year: i32, day: i32) -> Result<bool> {
    let count = names.len();
    let today = season(year, day, names);
    if names.len()!=count { save_collection(dir, names)?; }
    let key = data["seasonKey"].as_str().unwrap_or("");
    let automatic = key.rsplit_once(' ').is_some_and(|(n,_)| data["palette"]["name"] == n);
    if let Some((id,y)) = today {
        let name = NAMES[id];
        let next = format!("{name} {y}");
        if key == next { return Ok(false); }
        if !automatic || data["beforeSeason"].is_null() {
            data["beforeSeason"] = if data["palette"].is_object() { data["palette"].clone() }
                else { preset(BUILTIN[0], PRESETS[0]) };
        }
        data["seasonKey"] = next.into();
        data["palette"] = preset(name, FESTIVE[id]);
    } else {
        if key.is_empty() && data["beforeSeason"].is_null() { return Ok(false); }
        if automatic && data["beforeSeason"].is_object() { data["palette"] = data["beforeSeason"].take(); }
        data["beforeSeason"] = Value::Null;
        data["seasonKey"] = "".into();
    }
    Ok(true)
}

// Смешиваем до передачи в окна. Один расчёт при смене темы, без работы на кадрах.
// Ограниченная доля цвета сохраняет контраст и у белой, и у чёрной палитры.
fn mix(base: u32, color: u32, percent: u32) -> u32 {
    [0,8,16].into_iter().fold(0xff000000, |out, shift| {
        let channel = |v: u32| (v >> shift) & 255u32;
        out | ((channel(base)*(100-percent) + channel(color)*percent + 50)/100 << shift)
    })
}

// Под стеклом только градиент. Размываем его профиль один раз вместо фильтра всего окна.
fn glass(back: &[u32], panel: u32, opacity: u32) -> Vec<u32> {
    if opacity == 100 || back.len() == 1 { return vec![mix(back[0],panel,opacity)]; }
    let sample = |i: i32| {
        let n = i.clamp(0,32) as usize * (back.len()-1);
        mix(back[n/32],back[(n/32+1).min(back.len()-1)],(n%32*100/32) as u32)
    };
    (0..=32).map(|i| {
        let near = mix(sample(i-1),sample(i+1),50);
        let far = mix(sample(i-2),sample(i+2),50);
        mix(mix(sample(i),mix(near,far,20),63),panel,opacity)
    }).collect()
}

// Та же светлота и насыщенность фона, что в look.dart 0.1.1.
fn hsl(color: u32) -> (f64,f64,f64) {
    let channel = |s: u32| ((color >> s) & 255) as f64 / 255.;
    let (r,g,b) = (channel(16),channel(8),channel(0));
    let hi = r.max(g).max(b);
    let lo = r.min(g).min(b);
    let l = (hi+lo)/2.;
    let d = hi-lo;
    if d == 0. { return (0.,0.,l); }
    let h = if hi == r { (g-b)/d } else if hi == g { 2.+(b-r)/d } else { 4.+(r-g)/d };
    (h.rem_euclid(6.),d/(1.-(2.*l-1.).abs()),l)
}

fn rgb(h: f64, s: f64, l: f64) -> u32 {
    let a = s*l.min(1.-l);
    let channel = |n: f64| {
        let k = (n+h*2.)%12.;
        ((l-a*(k-3.).min(9.-k).clamp(-1.,1.))*255.).round() as u32
    };
    0xff000000 | channel(0.)<<16 | channel(8.)<<8 | channel(4.)
}

fn grey(color: u32) -> bool {
    let (r,g,b) = (color >> 16 & 255, color >> 8 & 255, color & 255);
    let hi = r.max(g).max(b);
    hi == 0 || (hi-r.min(g).min(b))*100 < 8*hi
}

// arc(step: 60) из look.dart. Оба окна принимают равноотстоящие точки.
// При разных шагах делим интервалы на 2, 3 или 6 без смещения исходных цветов.
fn arc(line: Vec<u32>) -> Vec<u32> {
    let steps = |pair: &[u32]| {
        let (a,sa,la) = hsl(pair[0]);
        let (b,sb,lb) = hsl(pair[1]);
        let mut turn = (b-a).rem_euclid(6.);
        if turn>3. { turn-=6.; }
        let count = if grey(pair[0]) || grey(pair[1]) { 1 } else { (turn.abs().ceil() as u32).max(1) };
        let at = move |i: u32| {
            let t = i as f64/count as f64;
            rgb((a+turn*t).rem_euclid(6.),sa+(sb-sa)*t,la+(lb-la)*t)
        };
        (count,at)
    };
    let parts = line.windows(2).map(|p| steps(p).0).fold(1, |n,m| {
        if n==1 || n==m {m} else if m==1 {n} else {6}
    });
    if parts==1 { return line; }
    let mut result = Vec::with_capacity((line.len()-1)*parts as usize+1);
    for pair in line.windows(2) {
        let (count,at) = steps(pair);
        let width = parts/count;
        for i in 0..count {
            let (start,end) = (at(i),at(i+1));
            for j in 0..width { result.push(mix(start,end,100*j/width)); }
        }
    }
    result.push(*line.last().unwrap());
    result
}

#[test]
fn gradient_preserves_hue_and_positions() {
    // Короткая дуга между зелёным и синим проходит через голубой.
    assert_eq!(arc(vec![0xff00ff00,0xff0000ff]), [0xff00ff00,0xff00ffff,0xff0000ff]);
    let line = arc(vec![0xffff0000,0xff00ffff,0xff00ff00]);
    assert_eq!(line[line.len()/2],0xff00ffff);
    assert_eq!(arc(vec![0xffcccccc,0xff555555]), [0xffcccccc,0xff555555]);
}

fn backdrop(line: &[u32], base: u32, tint: usize, dark: bool) -> Vec<u32> {
    let (h,s,l) = hsl(base);
    let amount = [0.,0.10,0.22,0.38][tint];
    let neutral = grey(line[0]);
    let sat = if neutral {s} else {(s+amount).min(1.)};
    let mut result = Vec::new();
    for (i,&c) in line.iter().enumerate() {
        let (hue,_,light) = hsl(c);
        let grey = neutral || grey(c);
        let hue = if grey { h } else { hue };
        let far = hsl(if dark {0x23242a} else {0xefeee9}).2;
        let light = if grey { l+(far-l)*amount/0.38*0.75 } else {light};
        let fraction = if line.len()==1 { 1. } else { i as f64/(line.len()-1) as f64 };
        let mut share = if neutral {1.} else {amount/0.38*0.8};
        if line.len()==1 { result.push(rgb(hue,sat,l)); }
        loop {
            let v = rgb(hue,sat,l+(light-l)*fraction*share);
            let linear = |shift: u32| {
                let x = ((v>>shift)&255) as f64/255.;
                if x<=0.04045 { x/12.92 } else { ((x+0.055)/1.055).powf(2.4) }
            };
            let y = 0.2126*linear(16)+0.7152*linear(8)+0.0722*linear(0);
            // Для основного цвета светлой темы (тон 40, Y ≈ 0,113) нужен контраст 3:1.
            if share<0.01 || (if dark {y<=0.14} else {y>=0.438}) {
                result.push(v);
                break;
            }
            share/=2.;
        }
    }
    arc(result)
}

// Как onRun в 0.1.1 — выбираем ползунок по худшему контрасту на палитре.
fn on_run(colors: &[Value]) -> u32 {
    fn luminance(color: u32) -> f64 {
        let channel = |shift: u32| {
            let v = ((color >> shift) & 255) as f64 / 255.;
            if v <= 0.04045 { v / 12.92 } else { ((v + 0.055) / 1.055).powf(2.4) }
        };
        0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }
    const INK: u32 = 0xff15171b;
    let dark = luminance(INK) + 0.05;
    let (a,b) = colors.iter().fold((21_f64,21_f64), |(a,b), c| {
        let l = luminance(c.as_u64().unwrap() as u32) + 0.05;
        (a.min(l.max(dark) / l.min(dark)), b.min(1.05 / l))
    });
    if a > b { INK } else { 0xffffffff }
}

#[test]
fn switch_keeps_contrast_on_light_and_dark_palettes() {
    assert_eq!(on_run(&[json!(0xffb020), json!(0xffffff)]), 0xff15171b);
    let gradient = json!([0x737373, 0xffffff, 0xffffff, 0xffffff, 0xffffff]);
    assert_eq!(on_run(gradient.as_array().unwrap()), 0xff15171b);
    assert_eq!(on_run(&[json!(0x25183d), json!(0x101215)]), 0xffffffff);
}

pub(crate) fn scheme(p: &Value, dark: bool, tint: usize, runs: bool, opacity: u32) -> Value {
    let mut line: Vec<u32> = p["colors"].as_array().unwrap().iter().map(|v| v.as_u64().unwrap() as u32).collect();
    let at = (p["seedAt"].as_u64().unwrap_or(0) as usize).min(line.len()-1);
    let seed = line[at];
    if at*2 >= line.len() { line.reverse(); }
    let (base, fg, panel) = if dark { (0x141518,0xffebebeeu32,0x1c1d21) } else { (0xf7f6f3,0xff1c1d21,0xffffff) };
    let wash = |color| {
        let (h,_,_) = hsl(seed);
        let (_,old,l) = hsl(color);
        if tint==0 || grey(seed) {color | 0xff000000} else {rgb(h,(old+[0.,0.10,0.22,0.38][tint]).min(1.),l)}
    };
    let back = if runs && tint>0 {backdrop(&line,base,tint,dark)} else {vec![wash(base)]};
    let panel = wash(panel);
    // На светлых участках рисунка сохраняем контраст подписей даже при сильной тонировке.
    let opacity_art = if dark {
        back.iter().fold(82u32, |alpha, c| {
            let square = |shift: u32| ((c>>shift)&255).pow(2);
            let level = ((21*square(16)+72*square(8)+7*square(0))/100).isqrt();
            alpha.min(255 * 102u32.saturating_sub(level) / (255-level).max(1))
        })
    } else { 60 };
    json!({"back":back,"artAlpha":opacity_art,"text":fg,"panel":panel,"glass":glass(&back,panel,opacity),
        "accent":mix(seed,if dark {0xffffff} else {0},if dark {42} else {45}),
        "selection":mix(base,seed,32)})
}

pub(crate) fn appearance(dir: &Path, patch: &Value, year: i32, day: i32) -> Result<Value> {
    let mut data = read(dir,"look.json",json!({}))?;
    let mut names = collected(dir)?;
    let valid_clock = (year,day) >= (2026,274) && year <= 2100;
    let mut dirty = valid_clock && wear(dir,&mut data,&mut names,year,day)?;
    let mut choices: Vec<_> = BUILTIN.iter().zip(PRESETS).map(|(n,c)| preset(n,c)).collect();
    let dates = crate::seasons::dates(year.clamp(2026,2100),day);
    let mut seasons = Vec::with_capacity(NAMES.len());
    for ((name,colors),dates) in NAMES.iter().zip(FESTIVE).zip(dates) {
        let available = names.iter().any(|s| s == name);
        if available { choices.push(preset(name,colors)); }
        seasons.push(json!({"name":name, "dates":dates, "available":available}));
    }
    let own = choices.len();
    let mut themes: Vec<_> = data["themes"].as_array().into_iter().flatten().take(13).filter_map(theme).collect();
    if let Some(name) = patch["remove"].as_str() {
        let i = themes.iter().position(|v| v["name"] == name).ok_or_else(|| Error::other(crate::i18n::tr("Тема не найдена")))?;
        themes.remove(i);
        if data["palette"]["name"] == name { data["palette"] = choices[0].clone(); }
        data["themes"] = json!(themes);
        dirty = true;
    }
    if let Some(colors) = patch.get("palette") {
        let next = theme(&json!({"name":"своя","colors":colors}))
            .ok_or_else(|| Error::other(crate::i18n::tr("Нужен хотя бы один цвет")))?;
        if data["palette"] != next { data["palette"] = next; dirty = true; }
    }
    if patch["custom"].is_object() {
        let v = &patch["custom"];
        let name = v["name"].as_str().unwrap_or("").trim();
        let same = |item: &Value| item["name"].as_str().is_some_and(|s| s.to_lowercase() == name.to_lowercase());
        if name.is_empty() || ["закат","своя"].iter().chain(BUILTIN).chain(NAMES).any(|s| s.to_lowercase() == name.to_lowercase()) {
            return Err(Error::other(crate::i18n::tr("Укажи другое название темы")));
        }
        let value = theme(v).ok_or_else(|| Error::other(crate::i18n::tr("Нужен хотя бы один цвет")))?;
        if let Some(slot) = themes.iter_mut().find(|t| same(t)) { *slot = value.clone(); }
        else if themes.len() < 13 { themes.push(value.clone()); }
        else { return Err(Error::other(crate::i18n::tr("Уже сохранено 13 тем. Удали одну из них"))); }
        data["themes"] = json!(themes);
        data["palette"] = value;
        dirty = true;
    }
    choices.extend(themes);
    if let Some(name) = patch["choose"].as_str() {
        let selected = choices.iter().find(|v| v["name"] == name).ok_or_else(|| Error::other(crate::i18n::tr("Тема недоступна")))?;
        if &data["palette"] != selected { data["palette"] = selected.clone(); dirty = true; }
    }
    for key in ["shade","tint","runs","slope","veil","blur","motion","wheel","tips","closeToTray"] {
        let v = &patch[key];
        if v.is_null() || data[key] == *v { continue; }
        let valid = match key {
            "shade" => ["system","light","dark"].contains(&v.as_str().unwrap_or("")),
            "tint" => TINTS.contains(&v.as_str().unwrap_or("")),
            "slope" => SLOPES.contains(&v.as_str().unwrap_or("")),
            "veil" => v.as_f64().is_some_and(|n| (0.85..=1.).contains(&n)),
            _ => v.is_boolean(),
        };
        if !valid { return Err(Error::other(crate::i18n::tr("Неверное значение настройки"))); }
        data[key] = v.clone();
        dirty = true;
    }
    if dirty { save(dir,"look.json",&data)?; }
    let raw = &data["palette"];
    let active = choices[..own].iter().find(|v| v["name"] == raw["name"]).cloned()
        .or_else(|| theme(raw)).unwrap_or_else(|| choices[0].clone());
    let tint = TINTS.iter().position(|s| data["tint"] == *s).unwrap_or(0);
    let slope = SLOPES.iter().position(|s| data["slope"] == *s).unwrap_or(0);
    let runs = data["runs"] != false;
    let shade = match data["shade"].as_str() { Some("system") => "system", Some("light") => "light", _ => "dark" };
    let blur = data["blur"].as_bool().unwrap_or(cfg!(target_os="linux"));
    let veil = data["veil"].as_f64().unwrap_or(1.).clamp(0.85,1.);
    let opacity = if blur { (veil*88.).round() as u32 } else { 100 };
    let scene = NAMES.iter().position(|name| active["name"] == *name).map_or(-1, |i| i as i32);
    Ok(json!({"scene":scene,"choices":choices,"own":own,"builtins":BUILTIN.len(),"active":active,"seasons":seasons,
        "dark":scheme(&active,true,tint,runs,opacity),"light":scheme(&active,false,tint,runs,opacity),
        "onRun":on_run(active["colors"].as_array().unwrap()),
        "shade":shade,"slope":slope,"runs":runs,"tint":tint,"motion":data["motion"] != false,
        "tips":data["tips"] != false,"wheel":data["wheel"] != false,"closeToTray":data["closeToTray"] == true,
        "blur":blur,"veil":veil}))
}

impl Session {
    pub(crate) fn look(&self, patch: &str, year: i32, day: i32) -> Result<String> {
        let dir = &self.profile.as_ref().ok_or_else(|| Error::other(crate::i18n::tr("Профиль не открыт")))?.dir;
        Ok(appearance(dir,&serde_json::from_str(patch)?,year,day)?.to_string())
    }
}

#[test]
fn season_art_follows_the_selected_palette_across_midnight() -> Result<()> {
    use crate::seasons::scene;
    let dir = &std::env::temp_dir().join(format!("scenes-{}",std::process::id()));
    std::fs::create_dir(dir)?;
    assert!(scene(-1).is_empty() && scene(NAMES.len() as i32).is_empty());
    let show = |patch: Value, y, d| appearance(dir, &patch, y, d).map(|p| p["scene"].as_i64().unwrap());
    assert_eq!(show(json!({}), 2026, 353)?, -1);
    assert_eq!(show(json!({}), 2026, 354)?, 0);
    assert_eq!(show(json!({}), 2027, 10)?, 0);
    assert_eq!(show(json!({}), 2027, 11)?, -1);
    save_collection(dir, &NAMES.iter().map(|s| s.to_string()).collect::<Vec<_>>())?;
    for (i, name) in NAMES.iter().enumerate() {
        let index = show(json!({"choose": name}), 2027, 12)?;
        assert_eq!(index, i as i64);
        let png = scene(index as i32);
        assert!(png.starts_with(b"\x89PNG\r\n\x1a\n"));
        assert_eq!(&png[16..24], &[0,0,3,128,0,0,0,224]);
    }
    assert_eq!(show(json!({"choose":"Vice"}), 2027, 13)?, -1);
    std::fs::remove_dir_all(dir)
}

#[test]
fn settings_preserve_profile_and_skip_idle_writes() -> Result<()> {
    use std::fs;
    use std::os::unix::fs::MetadataExt;
    let dir = &std::env::temp_dir().join(format!("look-{}",std::process::id()));
    fs::create_dir(dir)?;
    let path = dir.join("look.json");
    save(dir,"look.json",&json!({"width":753,"renderer":"impeller","future":12,"veil":-1,
        "palette":{"name":"Vice","colors":[0]},"slope":"round","tint":"strong"}))?;
    let inode = || fs::metadata(&path).unwrap().ino();
    let original = inode();
    let view = appearance(dir,&json!({}),2026,350)?;
    assert_eq!(view["active"]["colors"][0],0xff6b3fbeu32);
    assert_eq!(view["slope"],6);
    assert_eq!(view["veil"],0.85);
    assert!(view["tips"] == true && view["wheel"] == true);
    assert_eq!(view["closeToTray"], false);
    assert_eq!(view["light"]["back"].as_array().unwrap().len(),4);
    assert_eq!(inode(),original);
    let mut names = Vec::new();
    assert_eq!(season(2027,10,&mut names),season(2026,354,&mut names));
    assert_eq!(season(2027,11,&mut names),None);
    assert_eq!(season(2027,67,&mut names),Some((2,2027)));
    assert_eq!(names, ["Новый год", "Масленица", "8 Марта"]);
    assert_eq!(view["dark"]["glass"].as_array().unwrap().len(),33);
    assert_eq!(appearance(dir,&json!({}),1970,1)?["own"],10);
    let x = appearance(dir,&json!({}),2026,354)?;
    assert_eq!(x["active"]["name"],"Новый год");
    assert_eq!(x["seasons"][0]["available"],true);
    let y = appearance(dir,&json!({}),2026,350)?;
    assert_eq!(y["active"]["name"],"Vice");
    assert_eq!(y["own"],11);
    appearance(dir,&json!({"choose":"янтарный"}),2026,354)?;
    assert_eq!(appearance(dir,&json!({}),2026,350)?["active"]["name"],"янтарный");
    let change = json!({"shade":"light","custom":{"name":"Тест","colors":[1,2]},"motion":false,"runs":false,"tips":false,"wheel":false});
    let own = appearance(dir,&change,2026,350)?;
    assert_eq!(own["active"]["colors"][0],0xff000001u32);
    assert_eq!(own["dark"]["back"].as_array().unwrap().len(),1);
    appearance(dir,&json!({"closeToTray":true}),2026,350)?;
    let before = inode();
    assert!(appearance(dir,&json!({"custom":{"name":"vice","colors":[1]}}),2026,350).is_err());
    assert!(appearance(dir,&json!({"slope":"unknown"}),2026,350).is_err());
    assert!(appearance(dir,&json!({"tips":1}),2026,350).is_err());
    assert!(appearance(dir,&json!({"closeToTray":1}),2026,350).is_err());
    let again = appearance(dir,&json!({"motion":false,"wheel":false}),2026,350)?;
    assert_eq!(again["closeToTray"], true);
    assert!(again["tips"] == false && again["wheel"] == false);
    assert_eq!(inode(),before);
    assert_eq!(appearance(dir,&json!({"remove":"Тест"}),2026,350)?["active"]["name"],"Перелив");
    let palette = appearance(dir,&json!({"palette":[1,2]}),2026,350)?;
    assert_eq!(palette["active"]["name"],"своя");
    assert_eq!(palette["choices"].as_array().unwrap().len(),palette["own"].as_u64().unwrap() as usize);
    assert!(appearance(dir,&json!({"palette":[]}),2026,350).is_err());
    assert_eq!(appearance(dir,&json!({}),2026,350)?["active"],palette["active"]);
    let saved = read(dir,"look.json",Value::Null)?;
    assert_eq!((saved["width"].as_i64(),saved["future"].as_i64()),(Some(753),Some(12)));
    assert_eq!(saved["renderer"],"impeller");
    fs::remove_dir_all(dir)
}
