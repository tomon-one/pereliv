import 'dart:async' show unawaited;
import 'dart:io';
import 'dart:ui' show AppExitType;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show LicenseRegistry;
import 'package:flutter/services.dart';

import 'autostart.dart';
import 'carry.dart';
import 'catalog.dart' show Net, proxyTrouble;
import 'data.dart';
import 'discord.dart';
import 'edit.dart';
import 'install.dart';
import 'journal.dart';
import 'kit.dart';
import 'look.dart';
import 'playback.dart';
import 'playing.dart';
import 'portal.dart';
import 'rename.dart';
import 'library.dart' show Track, unreadableFiles;
import 'screen.dart';
import 'seasons.dart';
import 'side.dart' show duration;
import 'update.dart' show newsHome;
import 'updates.dart';
import 'upload.dart';
import 'version.dart';
import 'shapes.dart';
import 'window.dart' show SmoothWheel;

/// Страница: на ПК слева разделы, справа строки; на телефоне — один список. Опасное — в конце.
Future<void> showSettings(
  BuildContext context,
  Playback playback, {
  Future<int> Function()? reread,
  Future<void> Function()? rescan,
  void Function(List<Saved>)? onRenamed,
  List<Collected> collected = const [],
  DiscordSettings? discord,
  Look? look,
  DataPlace? data,
  VoidCallback? resetAll,
  Covers? covers,
  Updates? updates,
  bool instant = false,
  String? section,
  ValueChanged<String>? onSection,
  Keeper? keeper,
  Future<void> Function()? quit,
}) {
  Widget page(BuildContext context) => _Settings(
    playback: playback,
    reread: reread,
    rescan: rescan,
    onRenamed: onRenamed,
    collected: collected,
    discord: discord,
    look: look,
    data: data,
    resetAll: resetAll,
    covers: covers,
    updates: updates,
    section: section,
    onSection: onSection,
    keeper: keeper,
    quit: quit,
  );
  return Navigator.of(context).push(
    // Без выезда: прогрев под заставкой (home.dart _warm).
    instant
        ? PageRouteBuilder<void>(
            transitionDuration: Duration.zero,
            reverseTransitionDuration: Duration.zero,
            pageBuilder: (context, _, _) => page(context),
          )
        : MaterialPageRoute<void>(builder: page),
  );
}

const _paneWidth = 760.0;

const _navFrom = 860.0;

class _Settings extends StatefulWidget {
  const _Settings({
    required this.playback,
    this.reread,
    this.rescan,
    this.onRenamed,
    this.collected = const [],
    this.discord,
    this.look,
    this.data,
    this.resetAll,
    this.covers,
    this.updates,
    this.section,
    this.onSection,
    this.keeper,
    this.quit,
  });

  final Playback playback;

  final String? section;

  final ValueChanged<String>? onSection;

  final Keeper? keeper;

  final Future<void> Function()? quit;

  final Updates? updates;

  final Covers? covers;
  final Future<int> Function()? reread;
  final Future<void> Function()? rescan;
  final void Function(List<Saved>)? onRenamed;
  final List<Collected> collected;
  final DiscordSettings? discord;
  final Look? look;
  final DataPlace? data;
  final VoidCallback? resetAll;

  @override
  State<_Settings> createState() => _SettingsState();
}

SettingRow _toggle(
  String title,
  bool value,
  ValueChanged<bool>? set, {
  String? subtitle,
  bool last = false,
  Glyph? icon,
}) => SettingRow(
  title: title,
  subtitle: subtitle,
  last: last,
  icon: icon,
  lit: value,
  trailing: ExcludeFocus(
    child: Toggle(value: value, onChanged: set),
  ),
  onTap: set == null ? null : () => set(!value),
);

/// Узко (телефон) — ползунок под названием: иначе название рвалось посреди слова.
SettingRow _slideRow(
  BuildContext context, {
  required String title,
  String? subtitle,
  required LineSlider slider,
  required String shown,
  bool last = false,
  Glyph? icon,
}) {
  final narrow = MediaQuery.sizeOf(context).width < narrowBelow;
  final value = Text(
    shown,
    textAlign: TextAlign.right,
    style: TextStyle(color: Tone.of(context).mute),
  );
  return SettingRow(
    title: title,
    subtitle: subtitle,
    last: last,
    icon: icon,
    below: narrow ? slider : null,
    trailing: narrow
        ? value
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(width: 200, child: slider),
              SizedBox(width: 64, child: value),
            ],
          ),
  );
}

typedef _Part = ({String name, Glyph icon, List<Widget> rows});

class _SettingsState extends State<_Settings> {
  @override
  void initState() {
    super.initState();
    // После кадра: во время постройки шестерёнку не перерисовать.
    WidgetsBinding.instance.addPostFrameCallback((_) => widget.updates?.sawIt());
  }

  final _wheel = SmoothWheel();

  bool _reading = false;
  String? _done;
  late String? _at = widget.section;

  bool _scanning = false;

  Future<void> _rescan() async {
    setState(() => _scanning = true);
    await widget.rescan!();
    if (mounted) setState(() => _scanning = false);
  }

  static String _summary(List<Track> tracks) {
    var seconds = 0.0;
    var bytes = 0;
    for (final t in tracks) {
      seconds += t.info.seconds ?? 0;
      bytes += t.size;
    }
    return '${tracksLabel(tracks.length)} · ${duration(seconds)} · ${bytesLabel(bytes)}';
  }

  Future<void> _reread() async {
    setState(() => _reading = true);
    final n = await widget.reread!();
    if (!mounted) return;
    setState(() {
      _reading = false;
      _done = 'Перечитано: ${tracksLabel(n)}';
    });
  }

  void _go(String name) {
    setState(() => _at = name);
    widget.onSection?.call(name);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final chip = _chipKeys[name]?.currentContext;
      if (chip != null) Scrollable.ensureVisible(chip, alignment: 0.5, duration: const Duration(milliseconds: 200));
    });
  }

  void _swipe(List<_Part> all, double speed) {
    final i = all.indexWhere((p) => p.name == (_at ?? all.first.name));
    final next = i + (speed < 0 ? 1 : -1);
    if (next >= 0 && next < all.length) _go(all[next].name);
  }

  List<_Part> _parts(BuildContext context) {
    final playback = widget.playback;
    final look = widget.look;
    final desktop = !onPhone;
    final narrow = MediaQuery.sizeOf(context).width < narrowBelow;
    return [
      if (look != null) (name: 'Облик', icon: Glyph.brush, rows: _lookRows(context, look)),
      if (look != null)
        (
          name: 'Коллекция',
          icon: Glyph.sparkles,
          rows: [
            _Find(
              words: 'коллекция сезонные темы собрано хэллоуин новый год праздник',
              child: _CollectionRows(look: look, keeper: widget.keeper),
            ),
          ],
        ),
      (
        name: 'Проигрывание',
        icon: Glyph.play,
        rows: [
          _slideRow(
            context,
            icon: Glyph.animation,
            title: 'Плавный перелив',
            subtitle: 'Сколько секунд звучат вместе конец трека и начало следующего',
            slider: LineSlider(
              value: playback.blend,
              max: 12,
              divisions: 12,
              always: narrow,
              onChanged: (v) => playback.blend = v,
            ),
            shown: playback.blend == 0 ? 'выкл.' : '${playback.blend.round()} с',
          ),
          _toggle(
            'Выравнивать громкость',
            playback.leveling,
            (v) => playback.leveling = v,
            subtitle: 'Тихие и громкие записи звучат одинаково громко. Выключено — как записаны',
            icon: Glyph.levels,
          ),
          if (desktop)
            _toggle(
              'Записывать замер громкости в сами файлы',
              playback.writeGain,
              (v) => playback.writeGain = v,
              subtitle: 'Другие плееры узнают его из тегов. Выключено — только в памяти плеера',
              icon: Glyph.levels,
            ),
          if (desktop)
            _slideRow(
              context,
              icon: Glyph.fastForward,
              title: 'Шаг перемотки',
              subtitle: 'Стрелки ← и → на клавиатуре',
              slider: LineSlider(
                value: playback.seekStep.toDouble(),
                min: 1,
                max: 30,
                divisions: 29,
                always: narrow,
                onChanged: (v) => playback.seekStep = v.round(),
              ),
              shown: '${playback.seekStep} с',
            ),
          _slideRow(
            context,
            icon: Glyph.skipPrevious,
            title: 'Кнопка «Назад»',
            subtitle: 'Если трек играет дольше — «Назад» начинает его сначала, а не включает прошлый',
            last: true,
            slider: LineSlider(
              value: playback.backAfter,
              max: 10,
              divisions: 10,
              always: narrow,
              onChanged: (v) => playback.backAfter = v,
            ),
            shown: playback.backAfter == 0 ? 'выкл.' : '${playback.backAfter.round()} с',
          ),
        ],
      ),
      (
        name: 'Библиотека',
        icon: Glyph.library,
        rows: [
          // Не прочитавшиеся файлы — здесь: сообщение на главном экране закрывают.
          if (unreadableFiles.value case final bad when bad.isNotEmpty)
            SettingRow(
              icon: Glyph.alert,
              danger: true,
              title: 'Не прочитались: ${bad.length}',
              subtitle: 'Формат не поддерживается, испорчены, пусты или без доступа — в библиотеку не попали',
              trailing: GlyphIcon(Glyph.chevron, size: 20, color: Tone.of(context).mute),
              onTap: () => showUnreadable(context, bad),
            ),
          SettingRow(
            icon: Glyph.library,
            title: 'В библиотеке',
            subtitle: _summary(playback.library),
            trailing: widget.rescan == null
                ? null
                : _scanning
                ? const Spinner()
                : TextButton(onPressed: _rescan, child: const Text('Обновить')),
          ),
          _slideRow(
            context,
            icon: Glyph.lineSpacing,
            title: 'Высота строки в «Прослушивании»',
            subtitle: 'Ниже 48 — название и исполнитель в одну строку',
            slider: LineSlider(
              value: playback.rowHeight,
              min: 36,
              max: 60,
              divisions: 24,
              always: narrow,
              onChanged: (v) => playback.rowHeight = v,
            ),
            shown: '${playback.rowHeight.round()}',
          ),
          SettingRow(
            icon: Glyph.grid,
            title: 'Плиток в строке',
            subtitle: 'В «Библиотеке»',
            trailing: ValueMenu<int>(
              value: playback.columns,
              options: {0: 'по ширине окна', for (var n = 2; n <= 8; n++) n: '$n'},
              onChanged: (n) => playback.columns = n,
            ),
          ),
          if (desktop)
            _toggle(
              'Переносить файлы, брошенные в окно',
              playback.moveDropped,
              (v) => playback.moveDropped = v,
              subtitle: 'Иначе — копировать в папку музыки',
              icon: Glyph.fileMove,
            ),
          SettingRow(
            icon: Glyph.trash,
            title: 'Куда уходит удалённое',
            subtitle: 'Файл, удалённый из меню трека',
            trailing: ValueMenu<bool>(
              value: playback.eraseNow,
              options: const {false: 'в корзину', true: 'стереть сразу'},
              onChanged: (v) => playback.eraseNow = v,
            ),
          ),
          if (desktop)
            _toggle(
              'Пункт «Показать в папке»',
              playback.showFolder,
              (v) => playback.showFolder = v,
              subtitle: 'В меню трека: открыть папку с файлом',
              icon: Glyph.folderOpen,
            ),
          if (widget.reread != null)
            SettingRow(
              icon: Glyph.refresh,
              title: 'Перечитать теги всех файлов',
              subtitle: _done ?? 'Если теги правили другой программой',
              trailing: _reading ? const Spinner() : null,
              onTap: _reading ? null : _reread,
            ),
          if (widget.onRenamed case final onRenamed?)
            SettingRow(
              icon: Glyph.rename,
              title: 'Назвать файлы по тегам…',
              subtitle: '«Исполнитель - Название»',
              last: true,
              trailing: GlyphIcon(Glyph.chevron, size: 20, color: Tone.of(context).mute),
              onTap: () =>
                  showRenameByTags(context, tracks: playback.library, covers: widget.covers, onDone: onRenamed),
            ),
        ],
      ),
      if (look != null)
        (
          name: 'Удобство',
          icon: Glyph.hand,
          rows: [
            if (desktop)
              SettingRow(
                icon: Glyph.openFull,
                title: 'Как открывать окно',
                trailing: ValueMenu<Opening>(
                  value: look.opening,
                  options: {for (final o in Opening.values) o: o.label.toLowerCase()},
                  onChanged: (o) => look.update((l) => l.opening = o),
                ),
              ),
            // Телефон — нельзя (п. 37).
            _toggle(
              'Запускаться вместе с системой',
              desktop && startsWithSystem(),
              desktop
                  ? (v) {
                      final why = setStartWithSystem(v);
                      if (why != null) trouble(why, asked: true);
                      setState(() {});
                    }
                  : null,
              subtitle: desktop
                  ? 'Через автозапуск сеанса (~/.config/autostart). Hyprland и другие без него — строкой в своём конфиге'
                  : 'Android не даёт приложению открываться самому после включения телефона',
              // Не стрелка вниз: она у «Обновлений».
              icon: Glyph.clock,
            ),
            if (desktop)
              SettingRow(
                icon: Glyph.keyboard,
                title: 'Клавиши',
                subtitle: 'Что делают клавиши в окне плеера',
                trailing: GlyphIcon(Glyph.chevron, size: 20, color: Tone.of(context).mute),
                onTap: () => showPlayerKeys(context, playback),
              ),
            _toggle(
              desktop ? 'Подсказки под курсором' : 'Подсказки по долгому нажатию',
              look.tips,
              (v) => look.update((l) => l.tips = v),
              icon: Glyph.bulb,
            ),
            _toggle(
              'Анимации',
              look.motion,
              (v) => look.update((l) => l.motion = v),
              subtitle: 'Плавные переходы, отклик кнопок, волна на полосе времени, украшения тем. Выключены — всё меняется сразу',
              last: !desktop,
              icon: Glyph.animation,
            ),
            if (desktop)
              _toggle(
                'Прокрутка зажатым колесом',
                look.wheel,
                (v) => look.update((l) => l.wheel = v),
                subtitle: 'Нажать колесо мыши и вести: чем дальше от метки, тем быстрее',
                last: true,
                icon: Glyph.mouse,
              ),
          ],
        ),
      (
        name: 'Сеть',
        icon: Glyph.globe,
        rows: [
          _toggle(
            'Выходить в сеть',
            playback.netOn,
            (v) => playback.netOn = v,
            subtitle: 'Поиск, каталоги, обновления. Музыка с диска играет и без сети',
            icon: Glyph.globe,
          ),
          // Только http: сеть плеера другого не умеет.
          _TextSetting(
            icon: Glyph.globe,
            title: 'Прокси',
            // Системный прокси Android Dart не виден.
            shown: playback.proxy.isNotEmpty
                ? playback.proxy
                : desktop
                ? 'Нет — как в системе'
                : 'Нет — напрямую',
            hint: 'http://127.0.0.1:8080',
            start: playback.proxy,
            onSave: (v) {
              final why = proxyTrouble(v);
              if (why != null) return say(why, bad: true);
              playback.proxy = v;
            },
          ),
          _toggle(
            'Спрашивать Apple Music',
            playback.askApple,
            playback.netOn ? (v) => playback.askApple = v : null,
            subtitle: 'Искать там теги и обложки (вместе с Deezer); уходят только исполнитель и название',
            icon: Glyph.globeSearch,
          ),
          _toggle(
            'Показывать, где купить трек',
            playback.showShops,
            (v) => playback.showShops = v,
            subtitle: 'В меню трека и у находок — поддержать исполнителя',
            last: true,
            icon: Glyph.store,
          ),
        ],
      ),
      if (widget.updates case final updates?)
        (
          name: 'Обновления',
          icon: Glyph.update,
          rows: [
            _Find(
              words: 'обновления версия проверить обновить новая сборка выпуск',
              child: _UpdateRows(updates: updates, cache: widget.data?.cache),
            ),
          ],
        ),
      if (widget.discord case final discord?)
        (
          name: 'Discord',
          icon: Glyph.chat,
          rows: [
            _Find(
              words: 'показывать в discord что играет обложки куда класть imgur ключ своя картинка значок сердечко пауза убирать карточку',
              child: _DiscordRows(settings: discord),
            ),
          ],
        ),
      (
        name: 'Данные плеера',
        icon: Glyph.box,
        rows: [
          _Find(
            words: 'папка с данными хранить рядом с плеером сбросить накопленное обложки свой порядок все настройки журнал поделиться',
            child: _DataRows(
              playback: playback,
              data: widget.data,
              collected: widget.collected,
              resetAll: widget.resetAll,
            ),
          ),
          const _Find(
            words: 'перелив версия сборка лицензии исходники gpl авторские права',
            child: _Signature(),
          ),
        ],
      ),
    ];
  }

  final _chipKeys = <String, GlobalKey>{};

  bool _fromEdge = false;
  final _search = TextEditingController();
  bool _searching = false;

  @override
  void dispose() {
    _search.dispose();
    _wheel.dispose();
    super.dispose();
  }

  static bool _fits(Widget row, String q) => switch (row) {
    SettingRow(:final title, :final subtitle) => '$title ${subtitle ?? ''}'.toLowerCase().contains(q),
    _Find(:final words) => words.contains(q),
    _ => false,
  };

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final width = MediaQuery.sizeOf(context).width;
    final wide = width >= _navFrom;
    final sampleAside = width >= 1040 && widget.look != null;
    final listen = Listenable.merge([widget.playback, ?widget.look, ?widget.discord, ?widget.updates, unreadableFiles]);
    // Фокус внутри страницы, иначе клавиши до неё не доходят.
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): () => Navigator.maybePop(context)},
      child: Focus(
        autofocus: true,
        child: Scaffold(
          body: SafeArea(
            child: ListenableBuilder(
              listenable: listen,
              builder: (context, _) {
                final q = _search.text.trim().toLowerCase();
                final all = _parts(context);
                final at = _at ?? all.first.name;
                final parts = [
                  for (final p in all)
                    if (q.isEmpty ? p.name == at : p.name.toLowerCase().contains(q))
                      p
                    else if (q.isNotEmpty)
                      if (p.rows.where((r) => _fits(r, q)).toList() case final rows when rows.isNotEmpty)
                        (name: p.name, icon: p.icon, rows: rows),
                ];
                final sample = _Sample(playback: widget.playback, covers: widget.covers);
                final pane = SingleChildScrollView(
                  key: ValueKey(q.isEmpty ? at : 'поиск'),
                  controller: _wheel,
                  padding: EdgeInsets.fromLTRB(wide ? 32 : 12, 0, wide ? 32 : 12, 32),
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: _paneWidth),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (parts.isEmpty) const EmptyNote('Ничего не нашлось'),
                          for (final (i, part) in parts.indexed) ...[
                            Padding(
                              padding: const EdgeInsets.only(left: 4),
                              child: Caption(part.name, top: i == 0 ? 20 : 28),
                            ),
                            if (part.name == 'Облик' && !sampleAside && q.isEmpty) ...[
                              sample,
                              const SizedBox(height: 8),
                            ],
                            DecoratedBox(
                              decoration: BoxDecoration(
                                color: tone.raise,
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(color: tone.line),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 14),
                                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: part.rows),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                );
                final searchField = TextField(
                  controller: _search,
                  autofocus: !wide,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    hintText: wide ? 'Поиск' : 'Поиск по настройкам',
                    isDense: true,
                    prefixIcon: const GlyphIcon(Glyph.search, size: 18),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                );
                final title = Text(
                  'Настройки',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: tone.fg),
                );
                final back = Knob(icon: Glyph.back, tip: 'Назад', onTap: () => Navigator.maybePop(context));
                // Кнопка закреплена внизу, пока не открыт поиск с клавиатурой.
                final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
                final quit = widget.quit;
                final foot = q.isNotEmpty || keyboard || quit == null
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: TextButton(onPressed: quit, child: const Text('Закрыть плеер')),
                      );
                final switcher = AnimatedSwitcher(
                  duration: const Duration(milliseconds: 150),
                  layoutBuilder: (current, previous) => Stack(fit: StackFit.expand, children: [...previous, ?current]),
                  child: pane,
                );
                if (!wide) {
                  return Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(4, 8, 8, 4),
                        child: Row(
                          children: [
                            back,
                            const SizedBox(width: 4),
                            Expanded(
                              child: AnimatedSwitcher(
                                duration: const Duration(milliseconds: 150),
                                child: _searching
                                    ? SizedBox(height: 40, child: searchField)
                                    : SizedBox(
                                        height: 40,
                                        child: Align(alignment: Alignment.centerLeft, child: title),
                                      ),
                              ),
                            ),
                            Knob(
                              icon: _searching ? Glyph.close : Glyph.search,
                              tip: _searching ? 'Закрыть поиск' : 'Поиск',
                              onTap: () => setState(() {
                                _searching = !_searching;
                                if (!_searching) _search.clear();
                              }),
                            ),
                          ],
                        ),
                      ),
                      // Края ленты тают: видно, что она листается.
                      if (q.isEmpty)
                        SizedBox(
                          height: 52,
                          child: ShaderMask(
                            blendMode: BlendMode.dstIn,
                            shaderCallback: (r) => const LinearGradient(
                              colors: [Color(0x00FFFFFF), Colors.white, Colors.white, Color(0x00FFFFFF)],
                              stops: [0, 0.04, 0.88, 1],
                            ).createShader(r),
                            child: ListView(
                              scrollDirection: Axis.horizontal,
                              padding: const EdgeInsets.fromLTRB(12, 8, 32, 8),
                              children: [
                                for (final part in all)
                                  Padding(
                                    key: _chipKeys.putIfAbsent(part.name, GlobalKey.new),
                                    padding: const EdgeInsets.only(right: 8),
                                    child: _Chip(
                                      name: part.name,
                                      icon: part.icon,
                                      chosen: part.name == at,
                                      onTap: () => _go(part.name),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      const SizedBox(height: 4),
                      Divider(height: 1, color: tone.line),
                      Expanded(
                        child: GestureDetector(
                          // Жест «назад» системы, не смена вкладки.
                          onHorizontalDragStart: (d) {
                            final edges = MediaQuery.systemGestureInsetsOf(context);
                            final x = d.globalPosition.dx;
                            _fromEdge = x < edges.left + 24 || x > width - edges.right - 24;
                          },
                          onHorizontalDragEnd: q.isEmpty
                              ? (d) {
                                  final v = d.primaryVelocity ?? 0;
                                  if (v.abs() > 300 && !_fromEdge) _swipe(all, v);
                                }
                              : null,
                          child: switcher,
                        ),
                      ),
                      foot,
                    ],
                  );
                }
                // Колонки — свои группы обхода: иначе Tab шёл по высоте, чередуя левый список и страницу
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    FocusTraversalGroup(
                      child: Container(
                        width: 232,
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          border: Border(right: BorderSide(color: tone.line)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(children: [back, const SizedBox(width: 4), title]),
                            const SizedBox(height: 8),
                            searchField,
                            const SizedBox(height: 8),
                            for (final part in all)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 3),
                                child: _NavItem(
                                  name: part.name,
                                  icon: part.icon,
                                  chosen: part.name == at && q.isEmpty,
                                  onTap: () => _go(part.name),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    Expanded(
                      child: FocusTraversalGroup(
                        child: Column(
                          children: [
                            Expanded(child: switcher),
                            foot,
                          ],
                        ),
                      ),
                    ),
                    if (sampleAside)
                      SizedBox(
                        width: 280,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(0, 16, 24, 16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const Padding(padding: EdgeInsets.only(left: 4), child: Caption('Образец', top: 0)),
                              _Sample(playback: widget.playback, covers: widget.covers, tall: true),
                            ],
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _Find extends StatelessWidget {
  const _Find({required this.words, required this.child});

  final String words;
  final Widget child;

  @override
  Widget build(BuildContext context) => child;
}

class _Chip extends StatelessWidget {
  const _Chip({required this.name, required this.icon, required this.chosen, required this.onTap});

  final String name;
  final Glyph icon;
  final bool chosen;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final ink = chosen ? tone.bg : tone.fg;
    return Press(
      onTap: onTap,
      sink: 0.94,
      builder: (context, hover, _) => AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: chosen ? tone.fg : (hover ? tone.press : tone.hover),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: chosen ? tone.fg : tone.line),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            GlyphIcon(icon, size: 16, color: ink),
            const SizedBox(width: 6),
            Text(
              name,
              style: TextStyle(fontSize: 14, color: ink, fontWeight: chosen ? FontWeight.w600 : FontWeight.w500),
            ),
          ],
        ),
      ),
    );
  }
}

class _Signature extends StatelessWidget {
  const _Signature();

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'Перелив $appVersion · сборка $appBuild',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: tone.mute),
          ),
          const SizedBox(height: 2),
          Text(
            'Собрано задолго до рассвета',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 11, fontStyle: FontStyle.italic, color: tone.faint),
          ),
          const SizedBox(height: 6),
          // GPL-3 §5(d): авторское право, отсутствие гарантий, лицензия и где исходники — в самой программе
          Text(
            '© 2026 Tomon · GPL-3.0 или новее, без каких-либо гарантий',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 11, color: tone.faint),
          ),
          TextButton(onPressed: () => showLicenses(context), child: const Text('Лицензии и исходники')),
        ],
      ),
    );
  }
}

class _Sample extends StatelessWidget {
  const _Sample({required this.playback, this.covers, this.tall = false});

  final Playback playback;
  final Covers? covers;

  final bool tall;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    return ListenableBuilder(
      listenable: playback,
      builder: (context, _) {
        final track = playback.current;
        final side = tall ? 232.0 : 56.0;
        final cover = SizedBox.square(
          dimension: side,
          child: track == null
              ? NoCover(title: 'Перелив', size: side)
              : CoverImage(path: track.path, title: track.title, covers: covers, size: side),
        );
        final who = TrackTitles(track, size: 14, album: false);
        final line = PlaceLine(playback: playback, track: track);
        final t = transport(playback);
        final knobs = Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [t.shuffle, t.previous, t.play, t.next, t.repeat],
        );
        return Perch(
          seed: 1,
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: tone.bg,
              gradient: Theme.of(context).extension<LookShade>()?.backdrop?.gradient,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: tone.line),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: tall
                  ? [
                      cover,
                      const SizedBox(height: 12),
                      who,
                      const SizedBox(height: 10),
                      line,
                      const SizedBox(height: 8),
                      knobs,
                    ]
                  : [
                      Row(
                        children: [
                          cover,
                          const SizedBox(width: 12),
                          Expanded(child: who),
                        ],
                      ),
                      const SizedBox(height: 10),
                      line,
                      const SizedBox(height: 6),
                      knobs,
                    ],
            ),
          ),
        );
      },
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({required this.name, required this.icon, required this.chosen, required this.onTap});

  final String name;
  final Glyph icon;
  final bool chosen;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    return Press(
      onTap: onTap,
      sink: null,
      builder: (context, hover, _) {
        final lit = chosen || hover;
        return Container(
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(borderRadius: BorderRadius.circular(8), color: lit ? tone.hover : null),
          child: Row(
            children: [
              GlyphIcon(icon, size: 18, color: lit ? tone.fg : tone.mute),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    color: lit ? tone.fg : tone.mute,
                    fontWeight: chosen ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

List<Widget> _lookRows(BuildContext context, Look look) {
  final shades = {for (final s in Shade.values) s: s.label};
  void setShade(Shade s) => look.update((l) => l.shade = s);
  return [
    SettingRow(
      icon: Glyph.contrast,
      title: 'Тема',
      // Узко — выбор списком: три слова не влезают.
      trailing: MediaQuery.sizeOf(context).width < narrowBelow
          ? ValueMenu<Shade>(value: look.shade, options: shades, onChanged: setShade)
          : Choice<Shade>(value: look.shade, options: shades, onChanged: setShade),
    ),
    _ColorRow(look: look),
    SettingRow(
      icon: Glyph.bucket,
      title: 'Цвет в фоне',
      subtitle: 'Насколько цвет темы проступает на фоне окна',
      trailing: ValueMenu<Tint>(
        value: look.tint,
        options: {for (final t in Tint.values) t: t.label},
        onChanged: (t) => look.update((l) => l.tint = t),
      ),
    ),
    if (look.tint != Tint.none) ...[
      _toggle(
        'Переход в фоне',
        look.runs,
        (v) => look.update((l) => l.runs = v),
        subtitle: 'Фон переливается из одного цвета темы в другой',
        icon: Glyph.gradient,
      ),
      if (look.runs)
        SettingRow(
          icon: Glyph.arrowOut,
          title: 'Направление перехода',
          trailing: ValueMenu<Slope>(
            value: look.slope,
            options: {for (final s in Slope.values) s: s.label},
            onChanged: (s) => look.update((l) => l.slope = s),
          ),
        ),
    ],
    if (!onPhone)
      SettingRow(
        icon: Glyph.brush,
        title: 'Чем рисовать окно',
        subtitle: 'Артефакты на экране — попробуйте другой. Со следующего запуска',
        trailing: ValueMenu<Renderer>(
          value: look.renderer,
          options: {for (final r in Renderer.values) r: r.label},
          onChanged: (r) => look.update((l) => l.renderer = r),
        ),
      ),
    _toggle(
      'Размытие стекла',
      look.blur,
      (v) => look.update((l) => l.blur = v),
      subtitle: 'Окна и панели размывают то, что под ними. На слабом телефоне прокрутка с ним дёргается',
      last: !look.blur,
      icon: Glyph.blur,
    ),
    if (look.blur)
      _slideRow(
        context,
        icon: Glyph.drop,
        title: 'Непрозрачность стекла',
        subtitle: 'Насколько плотные очередь, окна и панель проигрывания',
        last: true,
        slider: LineSlider(
          value: look.veil,
          min: Look.minVeil,
          max: 1,
          divisions: 3,
          always: MediaQuery.sizeOf(context).width < narrowBelow,
          onChanged: (v) => look.update((l) => l.veil = v),
        ),
        shown: '${(look.veil * 100).round()} %',
      ),
  ];
}

class _ColorRow extends StatefulWidget {
  const _ColorRow({required this.look});

  final Look look;

  @override
  State<_ColorRow> createState() => _ColorRowState();
}

class _ColorRowState extends State<_ColorRow> {
  bool _editing = false;

  @override
  Widget build(BuildContext context) {
    final look = widget.look;
    final tone = Tone.of(context);
    final narrow = MediaQuery.sizeOf(context).width < narrowBelow;
    final own =
        !readyPalettes.contains(look.palette) && !look.themes.contains(look.palette) && seasonOf(look.palette) == null;
    void edit() => setState(() => _editing = true);
    final grid = GridView.count(
      crossAxisCount: narrow ? 4 : 5,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      childAspectRatio: 80 / 56,
      children: [
        for (final ready in readyPalettes)
          _Swatch(palette: ready, chosen: look.palette == ready, onTap: () => look.update((l) => l.palette = ready)),
        for (final theme in look.themes)
          _Swatch(
            palette: theme,
            chosen: look.palette == theme,
            onTap: () => look.update((l) => l.palette = theme),
            onForget: () => look.forgetTheme(theme),
          ),
        if (own) _Swatch(palette: look.palette, chosen: true, onTap: edit),
        _Swatch(palette: null, chosen: false, onTap: edit),
      ],
    );
    return SettingRow(
      icon: Glyph.palette,
      title: 'Цвет',
      trailing: Text(look.palette.name, style: TextStyle(color: tone.mute)),
      below: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          grid,
          AnimatedSize(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: _editing
                ? PaletteEditor(look: look, onClose: () => setState(() => _editing = false))
                : const SizedBox(width: double.infinity),
          ),
        ],
      ),
    );
  }
}

Widget _paletteDot(Tone tone, List<Color>? colors, {required bool chosen, required Widget hollow}) {
  final run = colors == null ? null : arc(colors);
  return Container(
    width: 24,
    height: 24,
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      gradient: run == null
          ? null
          : LinearGradient(colors: run.colors, stops: run.stops, begin: Alignment.topLeft, end: Alignment.bottomRight),
      border: run == null ? Border.all(color: tone.faint, width: 1.5) : null,
      boxShadow: chosen
          ? [BoxShadow(color: tone.bg, spreadRadius: 2), BoxShadow(color: tone.fg, spreadRadius: 3.5)]
          : null,
    ),
    child: run == null ? hollow : null,
  );
}

class _Swatch extends StatefulWidget {
  const _Swatch({required this.palette, required this.chosen, required this.onTap, this.onForget});

  final Palette? palette;
  final bool chosen;
  final VoidCallback onTap;
  final VoidCallback? onForget;

  @override
  State<_Swatch> createState() => _SwatchState();
}

class _SwatchState extends State<_Swatch> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final palette = widget.palette;
    final name = palette?.name ?? 'своя';
    Widget body = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onSecondaryTap: widget.onForget,
        onLongPress: widget.onForget,
        child: KeyTarget(
          onActivate: widget.onTap,
          onMenu: widget.onForget == null ? null : (_) => widget.onForget!(),
          child: Container(
            decoration: BoxDecoration(borderRadius: BorderRadius.circular(8), color: _hover ? tone.hover : null),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _paletteDot(
                  tone,
                  palette?.colors,
                  chosen: widget.chosen,
                  hollow: GlyphIcon(Glyph.add, size: 14, color: tone.mute),
                ),
                const SizedBox(height: 6),
                // Крупный шрифт — имя ужимается без многоточия.
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    name,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 12,
                      color: widget.chosen ? tone.fg : tone.mute,
                      fontWeight: widget.chosen ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (palette == null) return Tooltip(message: 'Своя палитра', child: body);
    if (widget.onForget != null) return Tooltip(message: 'Правая кнопка или долгое нажатие — забыть', child: body);
    return body;
  }
}

class _DiscordRows extends StatelessWidget {
  const _DiscordRows({required this.settings});

  final DiscordSettings settings;

  Future<void> _askCovers(BuildContext context) async {
    final yes = await askSheet(
      context,
      title: 'Показывать обложки?',
      text:
          'Сначала обложка альбома ищется в каталогах Apple Music и Deezer — туда '
          'уходят только исполнитель и название. Не нашлась — уменьшенная копия своей '
          'уйдёт в открытое хранилище, и ссылку на неё увидит любой, кому видна '
          'карточка в Discord.',
      yes: 'Показывать',
    );
    if (yes) settings.update((s) => s.covers = true);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _toggle(
          'Показывать в Discord, что играет',
          settings.show,
          (v) => settings.update((s) => s.show = v),
          icon: Glyph.eye,
        ),
        _toggle(
          'Показывать обложки',
          settings.covers,
          (v) => v ? _askCovers(context) : settings.update((s) => s.covers = false),
          subtitle: 'Из каталога, иначе копия в открытом хранилище',
          icon: Glyph.image,
        ),
        if (settings.covers) ...[
          SettingRow(
            icon: Glyph.cloudUp,
            title: 'Куда класть обложки',
            trailing: ValueMenu<CoverHost>(
              value: settings.host,
              options: {for (final h in CoverHost.values) h: h.label},
              onChanged: (h) => settings.update((s) => s.host = h),
            ),
          ),
          if (settings.host == CoverHost.imgur)
            _TextSetting(
              icon: Glyph.key,
              title: 'Ключ приложения Imgur',
              shown: settings.imgurKey.isEmpty ? 'Не задан — без него Imgur не примет' : maskKey(settings.imgurKey),
              hint: 'Client-ID с imgur.com',
              start: '',
              onSave: (v) => settings.update((s) => s.imgurKey = v),
            ),
        ],
        _TextSetting(
          icon: Glyph.imageAdd,
          title: 'Своя картинка для треков без обложки',
          shown: settings.customImage.isEmpty
              ? 'Нет — значок плеера'
              : settings.customImageUrl ?? 'Нужна ссылка https: ${settings.customImage}',
          hint: 'Ссылка https на картинку',
          start: settings.customImage,
          onSave: (v) => settings.update((s) => s.customImage = v),
        ),
        _toggle(
          'Значок плеера на карточке',
          settings.appIcon,
          (v) => settings.update((s) => s.appIcon = v),
          icon: Glyph.badge,
        ),
        _toggle(
          'Убирать карточку на паузе',
          settings.hideOnPause,
          (v) => settings.update((s) => s.hideOnPause = v),
          subtitle: 'Через 10 секунд паузы. Выключено — карточка остаётся с пометкой «На паузе»',
          icon: Glyph.pauseCircle,
        ),
        _toggle(
          'Сердечко у избранного вместо значка',
          settings.heart,
          (v) => settings.update((s) => s.heart = v),
          last: true,
          icon: Glyph.heartFull,
        ),
      ],
    );
  }
}

class _TextSetting extends StatefulWidget {
  const _TextSetting({
    this.icon,
    required this.title,
    required this.shown,
    required this.hint,
    required this.start,
    required this.onSave,
  });

  final Glyph? icon;
  final String title;
  final String shown;
  final String hint;
  final String start;
  final void Function(String) onSave;

  @override
  State<_TextSetting> createState() => _TextSettingState();
}

class _TextSettingState extends State<_TextSetting> {
  TextEditingController? _field;

  void _open() => setState(() => _field = TextEditingController(text: widget.start));

  void _close([String? value]) {
    if (value != null) widget.onSave(value.trim());
    setState(() {
      _field?.dispose();
      _field = null;
    });
  }

  @override
  void dispose() {
    _field?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final field = _field;
    return SettingRow(
      icon: widget.icon,
      title: widget.title,
      subtitle: widget.shown,
      trailing: field == null
          ? TextButton(onPressed: _open, child: const Text('Задать'))
          : TextButton(onPressed: _close, child: const Text('Отмена')),
      below: field == null
          ? null
          : CallbackShortcuts(
              bindings: {const SingleActivator(LogicalKeyboardKey.escape): _close},
              child: Padding(
                padding: const EdgeInsets.only(top: 8),
                child: TextField(
                  controller: field,
                  autofocus: true,
                  decoration: InputDecoration(hintText: widget.hint, isDense: true),
                  onSubmitted: _close,
                ),
              ),
            ),
    );
  }
}

class PaletteEditor extends StatefulWidget {
  const PaletteEditor({super.key, required this.look, required this.onClose});

  final Look look;
  final VoidCallback onClose;

  @override
  State<PaletteEditor> createState() => _PaletteEditorState();
}

class _PaletteEditorState extends State<PaletteEditor> {
  /// В HSV: у серого тон не теряется при движении.
  late final List<HSVColor> _colors = [for (final c in widget.look.palette.colors) HSVColor.fromColor(c)];
  int _at = 0;
  late final _hex = TextEditingController(text: hexOf(_colors.first.toColor()));
  late final _name = TextEditingController(
    text: widget.look.themes.contains(widget.look.palette) ? widget.look.palette.name : '',
  );
  bool _badHex = false;

  /// «Отменить» и уход из настроек возвращают это.
  late final Palette _before;
  bool _kept = false;

  @override
  void initState() {
    super.initState();
    _before = widget.look.palette;
  }

  List<Color> get _plain => [for (final c in _colors) c.toColor()];

  @override
  void dispose() {
    // После кадра: дерево уже разбирается.
    if (!_kept) {
      final look = widget.look;
      final before = _before;
      WidgetsBinding.instance.addPostFrameCallback((_) => look.tryPalette(before));
    }
    _hex.dispose();
    _name.dispose();
    super.dispose();
  }

  void _show() => widget.look.tryPalette(Palette(paletteOwn, _plain));

  void _pick(int i) => setState(() {
    _at = i;
    _hex.text = hexOf(_colors[i].toColor());
    _badHex = false;
  });

  void _set(HSVColor c) {
    setState(() {
      _colors[_at] = c;
      _hex.text = hexOf(c.toColor());
      _badHex = false;
    });
    _show();
  }

  void _cancel() {
    _kept = true;
    widget.look.tryPalette(_before);
    widget.onClose();
  }

  void _done() {
    _kept = true;
    widget.look.update((l) => l.palette = Palette(paletteOwn, _plain));
    widget.onClose();
  }

  /// Занято: по имени тема потерялась бы.
  String? get _nameTrouble {
    final name = _name.text.trim().toLowerCase();
    if (name.isEmpty) return null;
    // «закат» — прежнее имя «Cloudless».
    if (name == paletteOwn ||
        name == 'закат' ||
        [...readyPalettes, for (final s in seasons) s.palette].any((p) => p.name.toLowerCase() == name)) {
      return 'Имя занято готовой палитрой';
    }
    final known = widget.look.themes.any((t) => t.name.toLowerCase() == name);
    if (!known && widget.look.themes.length >= themesMost) return 'Своих тем уже $themesMost: сначала забыть одну';
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final c = _colors[_at];
    final run = arc(_plain);
    final narrow = MediaQuery.sizeOf(context).width < narrowBelow;
    // Узко — подпись над ползунком: «Насыщенность» съедала полосу.
    Widget slider(String label, double value, double max, HSVColor Function(double) change) {
      final line = LineSlider(value: value, max: max, onChanged: (v) => _set(change(v)));
      if (narrow) {
        return Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(label, style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
              line,
            ],
          ),
        );
      }
      return Row(
        children: [
          SizedBox(width: 110, child: Text(label)),
          Expanded(child: line),
        ],
      );
    }

    final canSave = _name.text.trim().isNotEmpty && _nameTrouble == null;
    final save = OutlinedButton(
      onPressed: canSave
          ? () {
              _kept = true;
              widget.look.saveTheme(_name.text, _plain);
              widget.onClose();
            }
          : null,
      child: const Text('Сохранить эту тему'),
    );
    final name = TextField(
      controller: _name,
      decoration: InputDecoration(labelText: 'Имя темы', errorText: _nameTrouble),
      onChanged: (_) => setState(() {}),
    );
    final tone = Tone.of(context);
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: tone.hover,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: tone.line),
      ),
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): _cancel},
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                for (final (i, one) in _colors.indexed)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    // Читалке экрана — имя и «выбран»: кружок сам ничего не говорит
                    child: Semantics(
                      button: true,
                      selected: i == _at,
                      label: 'Цвет ${i + 1}',
                      child: GestureDetector(
                        onTap: () => _pick(i),
                        child: KeyTarget(
                          onActivate: () => _pick(i),
                          radius: 18,
                          child: Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: one.toColor(),
                              shape: BoxShape.circle,
                              border: Border.all(color: i == _at ? scheme.onSurface : scheme.outlineVariant, width: 2),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                if (_colors.length < paletteMost)
                  IconButton(
                    tooltip: 'Добавить цвет',
                    onPressed: () {
                      setState(() {
                        _colors.add(c.withHue((c.hue + 40) % 360));
                        _pick(_colors.length - 1);
                      });
                      _show();
                    },
                    icon: const GlyphIcon(Glyph.plusCircle),
                  ),
                if (_colors.length > 1)
                  IconButton(
                    tooltip: 'Убрать этот цвет',
                    onPressed: () {
                      setState(() {
                        _colors.removeAt(_at);
                        _pick(_at.clamp(0, _colors.length - 1));
                      });
                      _show();
                    },
                    icon: const GlyphIcon(Glyph.minusCircle),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              _at == 0 ? 'Главный цвет: из него растёт тема' : 'Цвет перехода',
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            Container(
              height: 20,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                gradient: LinearGradient(colors: run.colors, stops: run.stops),
              ),
            ),
            const SizedBox(height: 8),
            slider('Тон', c.hue, 360, c.withHue),
            slider('Насыщенность', c.saturation, 1, c.withSaturation),
            slider('Яркость', c.value, 1, c.withValue),
            const SizedBox(height: 16),
            TextField(
              controller: _hex,
              decoration: InputDecoration(labelText: 'Цвет записью', errorText: _badHex ? 'Нужно #RRGGBB' : null),
              onSubmitted: (v) {
                final color = colorFromHex(v);
                if (color == null) return setState(() => _badHex = true);
                _set(HSVColor.fromColor(color));
              },
            ),
            const SizedBox(height: 16),
            if (narrow) ...[
              name,
              const SizedBox(height: 8),
              Align(alignment: Alignment.centerRight, child: save),
            ] else
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: name),
                  const SizedBox(width: 12),
                  Padding(padding: const EdgeInsets.only(top: 8), child: save),
                ],
              ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(onPressed: _cancel, child: const Text('Отменить')),
                const SizedBox(width: 6),
                FilledButton(onPressed: _done, child: const Text('Готово')),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _DataRows extends StatefulWidget {
  const _DataRows({required this.playback, this.data, this.collected = const [], this.resetAll});

  final Playback playback;
  final DataPlace? data;
  final List<Collected> collected;
  final VoidCallback? resetAll;

  @override
  State<_DataRows> createState() => _DataRowsState();
}

class _DataRowsState extends State<_DataRows> {
  String? _trouble;
  String? _done;

  Future<void> _resetCollected() async {
    final all = widget.collected;
    final chosen = {for (final c in all) c: c.on};
    final ready = ValueNotifier(chosen.containsValue(true));
    final yes = await askSheet(
      context,
      title: 'Сбросить накопленное',
      text: 'Музыка не трогается. Отмеченное уйдёт.',
      extra: StatefulBuilder(
        builder: (context, setInner) => Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final c in all)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(c.name),
                  subtitle: Text(c.note),
                  value: chosen[c],
                  onChanged: (v) {
                    setInner(() => chosen[c] = v!);
                    ready.value = chosen.containsValue(true);
                  },
                ),
            ],
          ),
        ),
      ),
      yes: 'Сбросить',
      danger: true,
      ready: ready,
    );
    ready.dispose();
    if (!yes || !mounted) return;
    final picked = [
      for (final c in all)
        if (chosen[c]!) c,
    ];
    final lost = [
      for (final c in picked)
        if (c.lost) c.name.toLowerCase(),
    ];
    if (lost.isNotEmpty) {
      final sure = await askSheet(
        context,
        title: 'Точно сбросить?',
        text: 'Уйдёт: ${lost.join(', ')}. Это не вернуть.',
        yes: 'Сбросить',
        danger: true,
      );
      if (!sure) return;
    }
    for (final c in picked) {
      c.forget();
    }
    if (mounted) setState(() => _done = 'Сброшено');
  }

  Future<void> _resetAll() async {
    final yes = await askSheet(
      context,
      title: 'Сбросить все настройки?',
      text:
          'Облик, сеть, Discord и прочее станут как после установки. '
          'Музыка, плейлисты, избранное, свои темы, а также вид библиотеки, порядок и повтор останутся.',
      yes: 'Сбросить',
      danger: true,
    );
    if (!yes) return;
    widget.resetAll?.call();
    if (mounted) setState(() => _done = 'Настройки сброшены');
  }

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final data = widget.data;
    final beside = data?.beside;
    final portable = beside != null && DataHome.isPortable(beside);
    final pending = beside != null && portable != (data!.folder.path == '${beside.path}/${DataHome.folderName}');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (data != null)
          SettingRow(
            icon: Glyph.folder,
            title: 'Папка с данными плеера',
            subtitle: '${data.folder.path} · ${bytesLabel(DataHome.sizeOf([data.folder, ?data.cache]))}',
            trailing: Platform.isLinux
                ? TextButton(
                    onPressed: () => openOutside(Uri.directory(data.folder.path)),
                    child: const Text('Открыть'),
                  )
                : null,
          ),
        if (beside != null)
          _toggle(
            'Хранить всё рядом с плеером',
            portable,
            (_) => setState(() => _trouble = DataHome.setPortable(beside, !portable)),
            subtitle:
                _trouble ??
                (pending
                    ? 'Переезд — при следующем запуске'
                    : 'Папка «${DataHome.folderName}» рядом с плеером: его можно унести целиком'),
            icon: Glyph.luggage,
          ),
        if (Journal.file case final journal?) ...[
          SettingRow(
            icon: Glyph.receipt,
            title: 'Журнал плеера',
            subtitle: 'Что происходило и что не вышло · ${bytesLabel(journal.existsSync() ? journal.lengthSync() : 0)}',
            trailing: TextButton(onPressed: () => shareJournal(journal), child: const Text('Поделиться')),
          ),
          SettingRow(
            icon: Glyph.tune,
            title: 'Что писать в журнал',
            trailing: ValueMenu<bool>(
              value: widget.playback.journalFull,
              options: const {false: 'кратко', true: 'подробно'},
              onChanged: (v) => setState(() => widget.playback.journalFull = v),
            ),
          ),
          _toggle(
            'Названия файлов и запросы',
            widget.playback.journalNames,
            (v) => setState(() => widget.playback.journalNames = v),
            subtitle: 'Названия файлов и запросы попадут в журнал; учитывать при отправке',
            icon: Glyph.badge,
          ),
        ],
        SettingRow(
          icon: Glyph.broom,
          title: 'Сбросить накопленное…',
          subtitle: _done ?? widget.collected.map((c) => c.name.toLowerCase()).join(', '),
          trailing: GlyphIcon(Glyph.chevron, size: 20, color: tone.mute),
          onTap: _resetCollected,
        ),
        if (widget.resetAll != null)
          SettingRow(icon: Glyph.reset, title: 'Сбросить все настройки…', danger: true, last: true, onTap: _resetAll),
      ],
    );
  }
}

class _UpdateRows extends StatefulWidget {
  const _UpdateRows({required this.updates, this.cache});

  final Updates updates;

  final Directory? cache;

  @override
  State<_UpdateRows> createState() => _UpdateRowsState();
}

class _UpdateRowsState extends State<_UpdateRows> {
  @override
  void initState() {
    super.initState();
    widget.updates.addListener(_changed);
  }

  @override
  void dispose() {
    widget.updates.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  static String _when(DateTime at) {
    final now = DateTime.now();
    final time = '${two(at.hour)}:${two(at.minute)}';
    return at.year == now.year && at.month == now.month && at.day == now.day
        ? 'сегодня в $time'
        : '${two(at.day)}.${two(at.month)} в $time';
  }

  Future<void> _install() async {
    final how = await widget.updates.install(widget.cache ?? Directory.systemTemp);
    // И при закрытых настройках: сорвалось — сказать
    if (troubleOf(how) case final trouble?) say(trouble, bad: true);
  }

  void _restart() {
    final image = appImagePath;
    if (image == null) return;
    unawaited(restartAppImage(image, () => ServicesBinding.instance.exitApplication(AppExitType.cancelable)));
  }

  @override
  Widget build(BuildContext context) {
    final updates = widget.updates;
    final news = updates.news;
    final checked = updates.checked;
    final share = updates.share;
    final String status;
    if (share != null) {
      status = share > 0 ? 'Скачивается · ${(share * 100).round()} %' : 'Скачивается…';
    } else if (updates.ready) {
      status = 'Поставлено — осталось перезапустить';
    } else if (updates.busy) {
      status = 'Проверяется…';
    } else if (news != null) {
      status = news.notes.isEmpty ? 'Вышло ${news.version}' : 'Вышло ${news.version}: ${news.notes}';
    } else if (checked == null) {
      status = 'Ещё не проверялось';
    } else if (!updates.reached) {
      // Сеть выключена в настройках — это не «нет связи»
      status = 'Не проверилось — ${Net.on ? 'нет связи' : 'сеть выключена'} · ${_when(checked)}';
    } else {
      status = 'Новее нет · проверено ${_when(checked)}';
    }
    final busy = updates.busy || share != null;
    final Widget action = switch ((news, updates.ready)) {
      (_, true) => TextButton(onPressed: _restart, child: const Text('Перезапустить')),
      (final _?, false) when canInstall => TextButton(onPressed: busy ? null : _install, child: const Text('Обновить')),
      (final _?, false) => TextButton(
        onPressed: () => openOutside(Uri.parse(newsHome.replaceFirst('/latest/download', '/latest'))),
        child: const Text('Скачать'),
      ),
      (null, false) => TextButton(onPressed: busy ? null : updates.check, child: const Text('Проверить')),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _toggle(
          'Узнавать о новых сборках',
          updates.auto,
          (v) => updates.auto = v,
          subtitle: 'Раз в полдня-сутки спрашивать, не вышло ли новое. Выключено — только кнопкой «Проверить»',
          icon: Glyph.bell,
        ),
        SettingRow(
          icon: Glyph.update,
          title: 'Перелив $appVersion',
          subtitle: status,
          trailing: busy && share == null ? const Spinner() : action,
          last: true,
        ),
      ],
    );
  }
}

/// Собранная надевается когда угодно; несобранная ждёт сезона.
class _CollectionRows extends StatelessWidget {
  const _CollectionRows({required this.look, this.keeper});

  final Look look;

  final Keeper? keeper;

  Future<void> _save(Keeper keeper) async {
    final File file;
    if (onPhone) {
      file = documentsCopy();
    } else {
      final at = await chooseSave(Carry.fileName);
      if (at == null) return;
      file = File(at);
    }
    if (keeper.carry.writeFile(file) case final why?) {
      trouble('Перенос не сохранился: $why', asked: true);
    } else {
      say('Перенос сохранён: ${shortPath(file.path)}');
    }
  }

  Future<void> _load(Keeper keeper) async {
    final picked = await chooseFile(title: 'Перенос');
    if (picked == null) return;
    String? text;
    try {
      text = await File(picked).readAsString();
    } on FileSystemException {
      // Не читается или не текст — ответ тот же
    }
    final carry = text == null ? null : Carry.read(text);
    if (carry == null) return trouble('Это не файл переноса «Перелива» или он испорчен', asked: true);
    if (carry.newer) return trouble('Файл переноса от более новой версии «Перелива» — сначала обновите плеер', asked: true);
    final added = keeper.take(carry);
    say(added.isEmpty ? 'Нового в переносе нет — всё уже есть' : 'Перенесено: $added');
  }

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final owned = seasons.where((s) => look.collected.contains(s.name)).toList();
    final ahead = seasons.where((s) => !look.collected.contains(s.name)).toList();
    final got = owned.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingRow(
          icon: Glyph.sparkles,
          title: 'Собрано тем: $got/${seasons.length}',
          subtitle: 'Тема собирается сама: в свой сезон она включается, а потом её можно надеть когда угодно',
          below: ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: SizedBox(
              height: 4,
              child: Stack(
                children: [
                  Positioned.fill(child: ColoredBox(color: tone.line)),
                  FractionallySizedBox(
                    widthFactor: seasons.isEmpty ? 0 : got / seasons.length,
                    child: const RunLine(width: double.infinity, height: 4),
                  ),
                ],
              ),
            ),
          ),
        ),
        // Несобранные — ниже и приглушённо, иначе не понять, какие есть.
        for (final (i, season) in owned.indexed)
          _SeasonRow(
            season: season,
            worn: look.palette == season.palette,
            onWear: () => look.update((l) => l.palette = season.palette),
            last: i == owned.length - 1,
          ),
        if (ahead.isNotEmpty) ...[
          const Caption('Ещё впереди', top: 20),
          for (final (i, season) in ahead.indexed)
            Opacity(
              opacity: 0.5,
              child: _SeasonRow(season: season, last: i == ahead.length - 1),
            ),
        ],
        // Свой заголовок: без него две строки читались как темы.
        if (keeper case final keeper?) ...[
          const Caption('Перенос', top: 20),
          SettingRow(
            icon: Glyph.luggage,
            title: 'Сохранить перенос тем',
            subtitle: 'Темы, избранное и плейлисты — одним файлом: на другой телефон или ПК, после переустановки',
            onTap: () => _save(keeper),
          ),
          SettingRow(
            icon: Glyph.download,
            title: 'Загрузить перенос тем',
            subtitle: 'Из файла переноса; своё не пропадёт — дополнится',
            last: !onPhone,
            onTap: () => _load(keeper),
          ),
          if (onPhone) ...[
            _toggle(
              'Напоминать о сезонных темах',
              look.remindSeasons,
              (v) => look.update((l) => l.remindSeasons = v),
              subtitle: 'Уведомление в первый день праздника, пока его тема не собрана',
              icon: Glyph.sparkles,
            ),
            _toggle(
              'Копия в «Документах»',
              look.keepDocs,
              (v) => look.update((l) => l.keepDocs = v),
              subtitle: 'Documents/Перелив: плеер удалят — коллекция останется; вернуть её — «Загрузить перенос тем»',
              icon: Glyph.folder,
            ),
            _toggle(
              'Копия Android',
              look.keepAndroid,
              (v) => look.update((l) => l.keepAndroid = v),
              subtitle: 'Коллекция и списки — в резервную копию Google и на новый телефон при переносе. Ключи и прокси туда не попадают',
              icon: Glyph.cloudUp,
              last: true,
            ),
          ],
        ],
      ],
    );
  }
}

class _SeasonRow extends StatelessWidget {
  const _SeasonRow({required this.season, this.worn = false, this.onWear, required this.last});

  final Season season;
  final bool worn;

  final VoidCallback? onWear;
  final bool last;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final got = onWear != null;
    final note = season.noteAt(DateTime.now());
    final dot = _paletteDot(
      tone,
      got ? season.palette.colors : null,
      chosen: worn,
      hollow: GlyphIcon(Glyph.lock, size: 13, color: tone.faint),
    );
    return SettingRow(
      icon: season.icon,
      lit: got,
      title: season.name,
      subtitle: got ? (worn ? 'Надета · сезон $note' : 'Сезон $note') : 'Придёт $note',
      last: last,
      onTap: worn ? null : onWear,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (got && !worn) ...[TextButton(onPressed: onWear, child: const Text('Надеть')), const SizedBox(width: 8)],
          dot,
          const SizedBox(width: 6),
        ],
      ),
    );
  }
}

String shortPath(String path) {
  const phone = '/storage/emulated/0';
  if (path == phone) return 'Память телефона';
  if (path.startsWith('$phone/')) return path.substring(phone.length + 1);
  final home = Platform.environment['HOME'];
  return home != null && home.isNotEmpty && path.startsWith('$home/') ? '~${path.substring(home.length)}' : path;
}

/// Текст GPL, адрес исходников и лицензии чужого кода: свои (`assets/notices.txt`) и собранные Flutter (NOTICES).
Future<void> showLicenses(BuildContext context) => openWindow<void>(context, (context) {
  final tone = Tone.of(context);
  Future<List<String>> parts() async {
    final own = await rootBundle.loadString('assets/notices.txt');
    final flutter = [
      await for (final entry in LicenseRegistry.licenses)
        '${entry.packages.join(', ')}\n\n${entry.paragraphs.map((p) => p.text).join('\n\n')}',
    ];
    return [...own.split('\n\n${'=' * 60}\n\n'), ...flutter];
  }

  return GlassWindow(
    body: FutureBuilder<List<String>>(
      future: parts(),
      builder: (context, got) => SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Caption('Лицензии и исходники', top: 0),
            SelectableText(
              'Исходники «Перелива»: https://github.com/tomon-one/pereliv',
              style: TextStyle(fontSize: 13, color: tone.fg),
            ),
            for (final part in got.data ?? const <String>[]) ...[
              const SizedBox(height: 16),
              SelectableText(part, style: TextStyle(fontSize: 12, color: tone.mute)),
            ],
            if (got.hasError) Text('Не прочитались: ${got.error}', style: TextStyle(color: tone.fg)),
          ],
        ),
      ),
    ),
  );
});
