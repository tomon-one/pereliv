import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding;

import 'catalog.dart' show Net;
import 'kit.dart';
import 'look.dart';
import 'memory.dart';
import 'shapes.dart';

part 'seasons_art.dart';

/// Сезонные темы: включаются сами в свой праздник и с этого дня собраны (потом надеваются когда угодно). Кончился сезон — возвращается прежняя тема, если её не меняли руками.
/// Дата — из сети; сети нет — часы устройства, если они не раньше [clockFloor].
class Season {
  const Season(
    this.palette, {
    required this.range,
    required this.icon,
    required this.back,
    required this.perch,
    required this.hint,
  });

  final Palette palette;

  final Glyph icon;

  /// Сезон года [year]: первый и последний день, включительно; может уйти в следующий год.
  final (DateTime, DateTime) Function(int year) range;

  final void Function(Canvas canvas, Size size, double t, bool dark) back;

  final void Function(Canvas canvas, Size size, int seed) perch;

  /// Напоминание в первый день сезона, пока тема не собрана; текст — намёком «загляни в плеер».
  final (String, String) hint;

  String get name => palette.name;

  int? yearAt(DateTime day) {
    final d = DateTime(day.year, day.month, day.day);
    for (final y in [day.year, day.year - 1]) {
      final (from, to) = range(y);
      if (!d.isBefore(from) && !d.isAfter(to)) return y;
    }
    return null;
  }

  String noteAt(DateTime day) {
    final y = yearAt(day) ?? (day.isAfter(range(day.year).$2) ? day.year + 1 : day.year);
    final (from, to) = range(y);
    String date(DateTime d) => '${d.day} ${monthsGenitive[d.month - 1]}';
    return from.month == to.month ? '${from.day}–${date(to)}' : '${date(from)} – ${date(to)}';
  }
}

(DateTime, DateTime) Function(int) _fixed(int m1, int d1, int m2, int d2) =>
    (y) => (DateTime(y, m1, d1), DateTime(m2 < m1 ? y + 1 : y, m2, d2));

DateTime orthodoxEaster(int y) {
  final d = (19 * (y % 19) + 15) % 30;
  final e = (2 * (y % 4) + 4 * (y % 7) - d + 34) % 7;
  return _days(DateTime(y, 3, 22 + d + e), 13);
}

const newYear = Palette('Новый год', [Color(0xFF4FC3F7), Color(0xFFB39DDB)]);
const valentine = Palette('День влюблённых', [Color(0xFFFF5C8A), Color(0xFFC2185B)]);
const maslenitsa = Palette('Масленица', [Color(0xFFFFB300), Color(0xFFFF7043)]);
const march8 = Palette('8 Марта', [Color(0xFFF06292), Color(0xFFFFD54F)]);
const aprilFools = Palette('День смеха', [Color(0xFF00C853), Color(0xFFFFC400), Color(0xFFFF3D00)]);
const easter = Palette('Пасха', [Color(0xFF80DEEA), Color(0xFFF48FB1)]);
const programmers = Palette('День программиста', [Color(0xFF00E676), Color(0xFF00B8D4)]);
const halloween = Palette('Хэллоуин', [Color(0xFFFF7A1A), Color(0xFF9B4DCA)]);
const mensDay = Palette('Мужской день', [Color(0xFF3F6FB5), Color(0xFFC9934A)]);

final seasons = <Season>[
  Season(
    newYear,
    range: _fixed(12, 20, 1, 10),
    icon: Glyph.snowflake,
    back: _snow,
    perch: _snowCap,
    hint: ('🎅 Хо-хо-хо', 'Новый год на носу, не время ли получить подарки?'),
  ),
  Season(
    valentine,
    range: _fixed(2, 11, 2, 16),
    icon: Glyph.heartFull,
    back: _hearts,
    perch: _heartsPerch,
    hint: ('💌 Кому-то пришла открытка', 'Загляни в Перелив, там что-то с сердечками'),
  ),
  Season(
    maslenitsa,
    range: (y) {
      final e = orthodoxEaster(y);
      return (_days(e, -55), _days(e, -49));
    },
    icon: Glyph.sun,
    back: _sun,
    perch: _pancakes,
    hint: ('🥞 Блины готовы', 'Масленица пришла, в Переливе тепло и солнечно'),
  ),
  Season(
    march8,
    range: _fixed(3, 5, 3, 10),
    icon: Glyph.flower,
    back: _petals,
    perch: _mimosa,
    hint: ('🌷 С 8 Марта!', 'Мимоза уже распустилась. Загляни в Перелив'),
  ),
  Season(
    aprilFools,
    range: _fixed(3, 31, 4, 2),
    icon: Glyph.smile,
    back: _confetti,
    perch: _partyHat,
    hint: ('🎉 Это не шутка', 'Ну, почти. Загляни в Перелив и проверь сам'),
  ),
  Season(
    easter,
    range: (y) {
      final e = orthodoxEaster(y);
      return (_days(e, -1), _days(e, 7));
    },
    icon: Glyph.egg,
    back: _eggs,
    perch: _eggsPerch,
    hint: ('🥚 Кто-то спрятал яйца', 'Одно из них ждёт тебя в Переливе'),
  ),
  Season(
    programmers,
    range: (y) {
      final day = DateTime(y, 1, 256);
      return (_days(day, -1), _days(day, 2));
    },
    icon: Glyph.terminal,
    back: _digits,
    perch: _coffee,
    hint: ('☕ 256-й день года', 'Кофе налит, тема скомпилирована. Осталось запустить'),
  ),
  Season(
    halloween,
    range: _fixed(10, 17, 11, 3),
    icon: Glyph.moon,
    back: _halloween,
    perch: _pumpkinPerch,
    hint: ('🎃 Кошелёк или жизнь?', 'Тыквы уже ждут тебя. Сладостей не надо, хватит заглянуть'),
  ),
  // Международный мужской день (не 23 февраля — тот только в СНГ).
  // С самого дня: в напоминании — «два праздника в один день» (19 ноября ещё
  // и Всемирный день туалета ООН)
  Season(
    mensDay,
    range: _fixed(11, 19, 11, 23),
    icon: Glyph.tie,
    back: _ties,
    perch: _hat,
    hint: ('👔 С Мужским днём!', 'Два праздника в один день. Один из них в Переливе'),
  ),
];

typedef Reminder = ({DateTime at, DateTime end, String title, String text});

/// Напоминания на два года вперёд — только о несобранных темах: идущий сезон плеер соберёт сам.
List<Reminder> seasonReminders(Set<String> collected, DateTime now) => [
  for (final s in seasons)
    if (!collected.contains(s.name))
      for (final y in [now.year - 1, now.year, now.year + 1, now.year + 2])
        if (s.range(y) case (final from, final to))
          if (DateTime(from.year, from.month, from.day, 12) case final at when at.isAfter(now))
            (at: at, end: DateTime(to.year, to.month, to.day, 23, 59), title: s.hint.$1, text: s.hint.$2),
]..sort((a, b) => a.at.compareTo(b.at));

/// Только для проверочной сборки: все темы собраны; в обычной false.
const allThemes = bool.fromEnvironment('PERELIV_ALL_THEMES');

Season? seasonOf(Palette palette) => seasons.where((s) => s.name == palette.name).firstOrNull;

/// Надеть тему сезона, если он пришёл и в этот сезон ещё не надевали; сезон кончился — вернуть прежнюю. Два сезона в один день — тот, что начался позже.
void wearSeason(Look look, DateTime now) {
  Season? season;
  int? year;
  for (final s in seasons) {
    final y = s.yearAt(now);
    if (y == null) continue;
    if (season == null || s.range(y).$1.isAfter(season.range(year!).$1)) (season, year) = (s, y);
  }
  if (season != null) {
    final key = '${season.name} $year';
    if (look.seasonKey == key) return;
    final fresh = !look.collected.contains(season.name);
    final worn = season.palette;
    look.update((l) {
      l.collect(worn.name);
      // Прежняя — что было надето, и чужая сезонная тоже; не надетая самим
      // прошлым праздником. Сезоны внахлёст: выбранная рукой посреди первого — тоже прежняя
      final wornByLast = l.seasonKey.startsWith('${l.palette.name} ');
      if (l.beforeSeason == null || !wornByLast) l.beforeSeason = l.palette;
      l.seasonKey = key;
      l.palette = worn;
    });
    if (fresh) say('Собрана тема «${season.name}» — теперь она в коллекции', icon: Glyph.sparkles);
    return;
  }
  final before = look.beforeSeason;
  if (before == null && look.seasonKey.isEmpty) return;
  look.update((l) {
    // Свою тему за сезон выбрали руками (и другую сезонную тоже) — её и оставить
    if (before != null && l.seasonKey.startsWith('${l.palette.name} ')) l.palette = before;
    l.beforeSeason = null;
    // Ключ живёт только в сезоне: часы, ушедшие назад за его начало, или ложная дата
    // иначе оставили бы его, и настоящий сезон вышел бы на раннем return без темы
    l.seasonKey = '';
  });
}

/// Время из сети: заголовок Date ответа GitHub. Сети нет или выключена — null, тогда решают часы устройства ([startSeasons]).
Future<DateTime?> netNow() async {
  if (!Net.on) return null;
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final request = await client.headUrl(Uri.https('github.com', '/')).timeout(const Duration(seconds: 10));
    final response = await request.close().timeout(const Duration(seconds: 10));
    final date = response.headers.value(HttpHeaders.dateHeader);
    await response.drain<void>();
    // Ответ-ошибка (портал входа, прокси) и неправдоподобная дата — не часы: 1970, 9999,
    // двузначный год RFC 850 (HttpDate.parse даёт 0026) надели бы чужой сезон
    if (date == null || response.statusCode >= 400) return null;
    final at = HttpDate.parse(date).toLocal();
    return at.isBefore(clockFloor) || at.year > 2100 ? null : at;
  } on Object {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// Проверить сезон сейчас и раз в три часа (плеер открыт сутками). Сети нет — часы устройства: иначе без интернета в праздник тема не собиралась бы.
Timer startSeasons(Look look, {Future<DateTime?> Function() clock = netNow, DateTime Function() local = DateTime.now}) {
  Future<void> check() async {
    final net = await clock();
    final now = net ?? local();
    // Сбитые часы устройства (1970 после разряда батареи) надели бы «Новый год 1969» и собрали его навсегда
    if (net == null && now.isBefore(clockFloor)) return;
    wearSeason(look, now);
  }

  unawaited(check());
  return Timer.periodic(const Duration(hours: 3), (_) => unawaited(check()));
}

/// Раньше этого дня плеера не было: часы, что показывают меньше, сбиты.
final clockFloor = DateTime(2026, 10);

/// Коллекция подписана ключом плеера без привязки к машине (плеер уносят целиком): правка руками или чужой файл — подпись не сходится, собранного нет.
final List<int> _vaultKey = utf8.encode('pereliv-collection-1:');

/// Ключ прежних версий: с номером машины. Такой файл читается и подписывается заново.
List<int> _machineKey() {
  var machine = '';
  try {
    if (Platform.isLinux) machine = File('/etc/machine-id').readAsStringSync().trim();
  } on Object {
    // Нет — ключ без машины
  }
  return utf8.encode('pereliv-collection-1:$machine');
}

/// День на [n] суток от [d]: календарём, сложение 24 часов сбивается на летнем времени.
DateTime _days(DateTime d, int n) => DateTime(d.year, d.month, d.day + n);

/// null — файл есть, но не читается (порча, подпись не сошлась): это не «тем нет».
Set<String>? readCollection(File file) {
  if (!file.existsSync()) return {};
  try {
    final [body, mark] = file.readAsStringSync().trim().split('.');
    String sign(List<int> key) => Hmac(sha256, key).convert(utf8.encode(body)).toString();
    final old = sign(_vaultKey) != mark;
    if (old && sign(_machineKey()) != mark) return null;
    final names = {for (final n in jsonDecode(utf8.decode(base64Url.decode(body))) as List) ?n as String?};
    if (old) writeCollection(file, names);
    return names;
  } on Object {
    return null;
  }
}

String? writeCollection(File file, Set<String> names) {
  final body = base64Url.encode(utf8.encode(jsonEncode([...names])));
  final mark = Hmac(sha256, _vaultKey).convert(utf8.encode(body)).toString();
  try {
    writeAtomic(file, utf8.encode('$body.$mark'));
    return null;
  } on FileSystemException catch (e) {
    return e.message;
  }
}

/// Украшения темы на фоне — под окном, поверх заливки; 20 кадров в секунду, с выключенными «Анимациями» стоят.
class SeasonDecor extends StatefulWidget {
  const SeasonDecor({super.key, required this.season, required this.motion});

  final Season season;
  final bool motion;

  @override
  State<SeasonDecor> createState() => _SeasonDecorState();
}

class _SeasonDecorState extends State<SeasonDecor> {
  final _time = ValueNotifier<double>(0);
  bool _ticking = false;
  bool _asked = false;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(SeasonDecor old) {
    super.didUpdateWidget(old);
    _sync();
  }

  /// Шаг — в кадр экрана: время от кадра, не от тика таймера (шаги через 22–78 мс дёргали украшения). Кадр просится только на шаг.
  /// Часы общие с волной полосы времени (Pulse): со своими кадры складываются.
  void _sync() {
    if (widget.motion && !_ticking) {
      _ticking = true;
      Pulse.bar.addListener(_ask);
    } else if (!widget.motion && _ticking) {
      _ticking = false;
      Pulse.bar.removeListener(_ask);
    }
  }

  // Окно не видно — кадров нет, и просьбы не копятся: одна на раз
  void _ask() {
    if (_asked || !inFront) return;
    _asked = true;
    SchedulerBinding.instance.scheduleFrameCallback((stamp) {
      _asked = false;
      if (mounted) _time.value = stamp.inMicroseconds / 1e6;
    });
  }

  @override
  void dispose() {
    if (_ticking) Pulse.bar.removeListener(_ask);
    _time.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    // Шаг — только перерисовка, без пересборки
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(size: Size.infinite, painter: _Back(widget.season, _time, dark)),
      ),
    );
  }
}

class _Back extends CustomPainter {
  _Back(this.season, this.time, this.dark) : super(repaint: time);

  final Season season;
  final ValueListenable<double> time;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) => season.back(canvas, size, time.value, dark);

  @override
  bool shouldRepaint(_Back old) => old.dark != dark || old.season != season;
}
