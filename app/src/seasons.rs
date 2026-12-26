pub(crate) const NAMES: &[&str] = &["Новый год", "День влюблённых", "Масленица", "8 Марта",
    "День смеха", "Пасха", "День программиста", "Хэллоуин", "Мужской день"];

// Тот же порядок, что у NAMES. В память окна распаковывается только выбранный рисунок.
pub(crate) fn scene(index: i32) -> &'static [u8] {
    const ART: [&[u8]; NAMES.len()] = [
        include_bytes!("../art/snow.png"), include_bytes!("../art/love.png"),
        include_bytes!("../art/sun.png"), include_bytes!("../art/spring.png"),
        include_bytes!("../art/party.png"), include_bytes!("../art/eggs.png"),
        include_bytes!("../art/terminal.png"), include_bytes!("../art/night.png"),
        include_bytes!("../art/hat.png"),
    ];
    ART.get(index as usize).copied().unwrap_or_default()
}

fn leap(year: i32) -> i32 {
    i32::from(year % 4 == 0 && (year % 100 != 0 || year % 400 == 0))
}

// Календарные дни с единицы. Конец новогоднего сезона переходит на следующий год.
pub(crate) fn calendar(year: i32) -> [(i32, i32); NAMES.len()] {
    let leap = leap(year);
    let before = [0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334];
    let day = |month: usize, date: i32| before[month - 1] + date + if month > 2 { leap } else { 0 };
    let d = (19 * (year % 19) + 15) % 30;
    let e = (2 * (year % 4) + 4 * (year % 7) - d + 34) % 7;
    let easter = day(3, 22) + d + e + 13;
    [
        (day(12, 20), 365 + leap + 10), (day(2, 11), day(2, 16)), (easter - 55, easter - 49),
        (day(3, 5), day(3, 10)), (day(3, 31), day(4, 2)), (easter - 1, easter + 7),
        (255, 258), (day(10, 17), day(11, 3)), (day(11, 19), day(11, 23)),
    ]
}

// Текущий или ближайший сезон. В январе новогодняя тема относится к декабрю.
pub(crate) fn dates(year: i32, day: i32) -> Vec<String> {
    let now = calendar(year);
    let next = calendar(year+1);
    let date = |y, d: i32| {
        let start = time::Date::from_ordinal_date(y, 1).unwrap();
        let date = start + time::Duration::days(i64::from(d - 1));
        format!("{:02}.{:02}.{:04}", date.day(), date.month() as u8, date.year())
    };
    (0..NAMES.len()).map(|i| {
        let (y, (start, end)) = if i == 0 && day <= 10 {
            (year-1, calendar(year-1)[0])
        } else if now[i].1 < day { (year+1, next[i]) } else { (year, now[i]) };
        format!("{} – {}",date(y,start),date(y,end))
    }).collect()
}

// Часовой пояс учитывает ОС. Для ближайшего начала достаточно двух календарей.
#[cfg(any(target_os = "android", test))]
pub(crate) fn next(missing: i32, year: i32, day: i32) -> Option<[i32; 4]> {
    for y in [year, year + 1] {
        let next = calendar(y).into_iter().enumerate()
            .filter(|(id, (start, _))| missing & (1 << id) != 0 && (y > year || *start >= day))
            .min_by_key(|(_, (start, _))| *start);
        if let Some((id, (start, end))) = next {
            return Some([y, start, end - start + 1, id as i32]);
        }
    }
    None
}

#[test]
fn closest_uncollected_season() {
    assert_eq!(dates(2026,350)[0],"20.12.2026 – 10.01.2027");
    assert_eq!(dates(2026,350)[5],"01.05.2027 – 09.05.2027");
    assert_eq!(dates(2027,10)[0],dates(2026,350)[0]);
    assert_eq!(dates(2027,11)[0],"20.12.2027 – 10.01.2028");
    assert_eq!(dates(2028,255)[6],"11.09.2028 – 14.09.2028");
    assert_eq!(next(0, 2026, 1), None);
    assert_eq!(next(511, 2026, 354), Some([2026, 354, 22, 0]));
    assert_eq!(next(511, 2026, 355), Some([2027, 42, 6, 1]));
    assert_eq!(next(510, 2026, 354), Some([2027, 42, 6, 1]));
    // В 2026 году Пасха 12 апреля, в 2027 — 2 мая, Масленица позже начала темы 8 Марта.
    assert_eq!(next(1 << 5, 2026, 1), Some([2026, 101, 9, 5]));
    assert_eq!(next(511, 2027, 43), Some([2027, 64, 6, 3]));
    assert_eq!(next(511, 2027, 65), Some([2027, 67, 7, 2]));
    assert_eq!(next(511, 2028, 255), Some([2028, 255, 4, 6]));
    assert_eq!(next(511, 2028, 256), Some([2028, 291, 18, 7]));
}
