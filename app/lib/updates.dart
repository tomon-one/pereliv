import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'catalog.dart' show Net;
import 'install.dart';
import 'memory.dart';
import 'update.dart';
import 'version.dart';

/// Обновления в плеере (`update.json`): спросить по сроку, помнить пришедшее и виденное, решить, насколько громко сказать.
/// Вопрос и подпись — `update.dart`, установка — `install.dart`.
class Updates extends ChangeNotifier {
  Updates(this.memory, {Random? random, DateTime Function()? now, Future<Asked> Function()? ask, this.key = releaseKey})
    : _random = random ?? Random(),
      _now = now ?? DateTime.now,
      _ask = ask ?? askNews;

  final File memory;

  /// Ключ подписи выпусков: запись из памяти без неё не принимается, иначе правка `update.json` поставила бы любую сборку.
  final String key;
  final Random _random;
  final DateTime Function() _now;
  final Future<Asked> Function() _ask;
  Timer? _timer;

  News? news;

  DateTime? next;
  Duration? _span;

  /// Версия, о которой знают: заглянули в настройки — гаснет точка; закрыли строку; показали окно.
  String seen = '';
  String closed = '';
  String shown = '';

  /// С каких пор видим непоставленный выпуск и какая сборка стояла: по ним тихое растёт до строки (`grownUp`).
  DateTime? _since;
  int _sinceBuild = 0;

  DateTime? checked;
  bool reached = true;

  bool busy = false;

  /// «Узнавать о новых сборках»: выключено — сам не спрашивает, «Проверить» работает.
  bool get auto => _auto;
  bool _auto = true;

  set auto(bool on) {
    _auto = on;
    start();
    _save();
  }

  void load() {
    try {
      // Испорченный файл — прежняя копия: иначе выключенная проверка выпусков включалась сама
      final j = readKept(memory, (j) => j is Map<String, Object?>).$1! as Map<String, Object?>;
      news = j['news'] is Map ? News.fromJson(jsonEncode(j['news'])) : null;
      next = DateTime.tryParse('${j['next'] ?? ''}')?.toLocal();
      // Часы убегали вперёд при прошлой проверке: срок дальше предела не держится
      final latest = _now().add(checkTo);
      if (next case final at? when at.isAfter(latest)) next = latest;
      _span = j['span'] is int ? Duration(minutes: j['span'] as int) : null;
      seen = '${j['seen'] ?? ''}';
      closed = '${j['closed'] ?? ''}';
      shown = '${j['shown'] ?? ''}';
      _since = DateTime.tryParse('${j['since'] ?? ''}')?.toLocal();
      _sinceBuild = j['sinceBuild'] is int ? j['sinceBuild'] as int : 0;
      checked = DateTime.tryParse('${j['checked'] ?? ''}')?.toLocal();
      reached = j['reached'] != false;
      _auto = j['auto'] != false;
    } on Object {
      // Нет памяти или испорчена — как впервые
    }
    final have = news;
    if (have != null && (!isNewer(have.version, appVersion) || checkSignature(have, key: key) != Signed.ours)) news = null;
    if (pileOutdated(from: _sinceBuild, now: appBuild)) _since = null;
  }

  void _save() {
    saveJson(memory, {
      'news': news?.toJson(),
      // Мгновение с поясом (UTC): местное без пояса после переезда в другой пояс сдвигалось на разницу
      'next': next?.toUtc().toIso8601String(),
      'span': _span?.inMinutes,
      'seen': seen,
      'closed': closed,
      'shown': shown,
      'since': _since?.toUtc().toIso8601String(),
      'sinceBuild': _sinceBuild,
      'checked': checked?.toUtc().toIso8601String(),
      'reached': reached,
      'auto': _auto,
    });
    notifyListeners();
  }

  void start() {
    _timer?.cancel();
    _timer = null;
    if (!_auto || !Net.on) return;
    final at = next;
    if (at == null || !_now().isBefore(at)) {
      unawaited(check());
    } else {
      _timer = Timer(at.difference(_now()), () => unawaited(check()));
    }
  }

  Future<void> check() async {
    if (busy || !Net.on) return;
    busy = true;
    notifyListeners();
    final asked = await _ask();
    busy = false;
    checked = _now();
    reached = asked is! NotReached;
    switch (asked) {
      // Подписанная, но старее уже пришедшей — повтор прежнего файла (откат на площадке): пришедшее не стирается
      case Fresh(news: final fresh) when news != null && isNewer(news!.version, fresh.version):
        _plan(_span = nextCheck(_random, last: _span));
      case NothingNew() when news != null && isNewer(news!.version, appVersion):
        _plan(_span = nextCheck(_random, last: _span));
      case Fresh(news: final fresh):
        if (news?.version != fresh.version && _since == null) {
          _since = _now();
          _sinceBuild = appBuild;
        }
        news = fresh;
        _plan(_span = nextCheck(_random, last: _span));
      case NothingNew():
        news = null;
        _since = null;
        _plan(_span = nextCheck(_random, last: _span));
      case NotReached():
        _plan(checkAgainOffline);
    }
    _save();
  }

  void _plan(Duration after) {
    next = _now().add(after);
    _timer?.cancel();
    _timer = _auto && Net.on ? Timer(after, () => unawaited(check())) : null;
  }

  Urgency? get how {
    final n = news;
    if (n == null || !Net.on) return null;
    final since = _since;
    return grownUp(
      n.urgency,
      behind: n.release - appBuild,
      waited: since == null ? Duration.zero : _now().difference(since),
    );
  }

  Urgency? get mark => how == null ? null : markFor(news, seen: seen, how: how!);
  bool get strip => how != null && showStrip(news, closed: closed, how: how!);
  bool get ring => how != null && ringUrgent(news, shown: shown, how: how!);

  void sawIt() {
    final v = news?.version;
    if (v == null || seen == v) return;
    seen = v;
    _save();
  }

  void closeStrip() {
    closed = news?.version ?? closed;
    _save();
  }

  void rang() {
    shown = news?.version ?? shown;
    _save();
  }

  /// Доля скачанного, пока идёт установка; null — не идёт. Здесь, а не в окне: закрытые и открытые снова
  /// настройки показывали «Проверяется…» вместо процента.
  double? share;

  /// Поставлено, осталось перезапустить.
  bool ready = false;

  Future<Installed> install(Directory cache, {void Function(Installing)? onStep}) async {
    final n = news;
    if (n == null) return Installed.notFetched;
    if (checkSignature(n, key: key) != Signed.ours) return Installed.wrong;
    busy = true;
    share = 0;
    notifyListeners();
    try {
      final image = appImagePath;
      final how = image == null
          ? Installed.readOnly
          : await installAppImage(
              n,
              File(image),
              onStep: (step) {
                share = step.share;
                notifyListeners();
                onStep?.call(step);
              },
            );
      ready = how == Installed.ready && !Platform.isAndroid;
      return how;
    } finally {
      busy = false;
      share = null;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}
