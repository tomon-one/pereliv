import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'catalog.dart';
import 'portal.dart';
import 'journal.dart' show trouble;
import 'data.dart' show bytesLabel;
import 'engine.dart';
import 'kit.dart';
import 'library.dart';
import 'lists.dart';
import 'phone.dart' show HalfWritten, finishWrite, renameTrack, whyNoWrite;
import 'screen.dart';
import 'shapes.dart';

class TrackEditing extends InheritedWidget {
  const TrackEditing({super.key, required this.edit, this.put, this.folder, this.remove, required super.child});

  final void Function(BuildContext context, Track track) edit;

  final void Function(Track track, {required bool next})? put;

  /// Есть ли пункт «Показать в папке» (ПК, настройка); спрашивается при открытии меню.
  final bool Function()? folder;

  final Future<void> Function(BuildContext context, Track track)? remove;

  static TrackEditing? maybeOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType<TrackEditing>();

  @override
  bool updateShouldNotify(TrackEditing old) =>
      edit != old.edit || put != old.put || folder != old.folder || remove != old.remove;
}

// Фоновая работа — вне виджета: замыкание в методе утянуло бы виджет, а его в другой поток не передать.

Future<(Uint8List?, String?)> _prepare(String enginePath, Uint8List bytes) => Isolate.run(() {
  final engine = Engine.open(enginePath);
  if (engine == null) return (null, 'движок не найден');
  final jpeg = engine.prepareCover(bytes);
  return (jpeg, jpeg == null ? engine.lastError() : null);
});

Future<(GainWrite, String?)> _write(
  String enginePath,
  String path, {
  String? title,
  String? artist,
  String? album,
  String? year,
  Uint8List? cover,
  bool removeCover = false,
}) => Isolate.run(() {
  final engine = Engine.open(enginePath);
  if (engine == null) return (GainWrite.failed, 'движок не найден');
  final r = engine.writeTags(
    path,
    title: title,
    artist: artist,
    album: album,
    year: year,
    cover: cover,
    removeCover: removeCover,
  );
  return (r, r == GainWrite.written ? null : engine.lastError());
});

bool _denied(String? error) =>
    error != null && RegExp(r'os error (1|13)\)|not permitted|denied', caseSensitive: false).hasMatch(error);

typedef Saved = ({String from, String? to});

/// «Исполнитель - Название» — годное имя файла и на телефоне, и в Windows (без `/ \ : * ? " < > |`, точек в конце: «Misery.» дало бы «Misery..flac»).
String nameByTags(String? artist, String title) {
  final raw = [if (artist != null && artist.trim().isNotEmpty) artist.trim(), title.trim()].join(' - ');
  return raw
      .replaceAll(RegExp(r'\s*:\s+'), ' - ') // «03.45: No Sleep» → «03.45 - No Sleep»
      .replaceAll('"', "'")
      .replaceAll(RegExp(r'[*?]'), '')
      .replaceAll(RegExp(r'[/\\:<>|\x00]'), '-')
      // Перевод строки, ESC и другие управляющие из тега в имени файла не нужны: журнал и окна ломались о них
      .replaceAll(RegExp(r'[\x01-\x1f\x7f]+'), ' ')
      .replaceAll(RegExp(r' {2,}'), ' ')
      .replaceFirst(RegExp(r'^[.\s]+'), '')
      .replaceFirst(RegExp(r'[.\s]+$'), '');
}

/// Окно «Изменить трек…»: пишутся только тронутые поля; не записалось — имя файла не меняется.
class EditTrack extends StatefulWidget {
  const EditTrack({
    super.key,
    required this.track,
    required this.covers,
    required this.onSaved,
    this.enginePath,
    this.lists,
    this.search = _strictCatalogs,
    this.yearOf = deezerYear,
    this.download = fetchBytes,
  });

  final Track track;
  final Covers covers;
  final void Function(Saved saved) onSaved;

  final Lists? lists;

  final Future<List<Found>> Function(String query) search;
  final Future<String?> Function(int albumId) yearOf;
  final Future<Uint8List?> Function(Uri uri) download;

  final String? enginePath;

  @override
  State<EditTrack> createState() => _EditTrackState();
}

enum _Cover { keep, remove, set }

class _EditTrackState extends State<EditTrack> with SingleTickerProviderStateMixin {
  late final _tabs = TabController(length: 3, vsync: this);
  late final Track track = widget.track;
  late final _title = TextEditingController(text: track.info.title ?? '');
  late final _artist = TextEditingController(text: track.info.artist ?? '');
  late final _album = TextEditingController(text: track.info.album ?? '');
  late final _year = TextEditingController(text: track.info.year ?? '');
  late final _name = TextEditingController(text: _stem(track.path));

  _Cover _cover = _Cover.keep;

  List<Found>? _found;
  bool _searching = false;
  Found? _chosen;

  String? _tookFrom;
  Uint8List? _newCover;
  String? _problem;
  bool _busy = false;

  static String _stem(String path) => splitName(fileName(path)).stem;

  String get _ext => splitName(fileName(track.path)).ext;

  String get _enginePath => widget.enginePath ?? Engine.fileName;

  @override
  void dispose() {
    for (final c in [_title, _artist, _album, _year, _name]) {
      c.dispose();
    }
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _pickCover() async {
    final file = await chooseFile(title: 'Обложка', kinds: pictures);
    if (file == null) return;
    final Uint8List bytes;
    try {
      bytes = await readCoverFile(file);
    } on FileSystemException catch (e) {
      if (mounted) setState(() => _problem = 'Обложка не читается: ${e.osError?.message ?? e.message}');
      return;
    }
    final (jpeg, error) = await _prepare(_enginePath, bytes);
    if (!mounted) return;
    setState(() {
      if (jpeg == null) {
        _problem = 'Обложка не годится: $error';
      } else {
        _problem = null;
        _cover = _Cover.set;
        _newCover = jpeg;
      }
    });
  }

  /// Apple Music выключен в настройках — его и не называть.
  String get _catalogs => Net.apple ? 'Apple Music и Deezer' : 'Deezer';

  Future<void> _search() async {
    final query = [_artist.text.trim(), _title.text.trim()].where((s) => s.isNotEmpty).join(' ');
    setState(() {
      _searching = true;
      _chosen = null;
    });
    List<Found>? found;
    try {
      found = await widget.search(query.isEmpty ? _stem(track.path) : query);
    } on CatalogsSilent catch (e) {
      // Каталоги не ответили — это не «не нашлось»: причина уже в сообщении
      trouble('$e', asked: true);
      found = null;
    }
    if (!mounted) return;
    setState(() {
      _searching = false;
      _found = found;
    });
  }

  Future<void> _choose(Found found) async {
    var chosen = found;
    if (chosen.year == null && chosen.albumId != null) chosen = chosen.withYear(await widget.yearOf(chosen.albumId!));
    if (mounted) setState(() => _chosen = chosen);
  }

  void _take(TextEditingController c, String value) {
    c.text = value;
    setState(() => _tookFrom = _chosen?.source);
  }

  Future<void> _takeCover() async {
    final url = _chosen?.cover;
    if (url == null) return;
    setState(() => _busy = true);
    final bytes = await widget.download(Uri.parse(url));
    final (jpeg, error) = bytes == null ? (null, 'не скачалась') : await _prepare(_enginePath, bytes);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (jpeg == null) {
        _problem = 'Обложка из каталога: $error';
      } else {
        _cover = _Cover.set;
        _newCover = jpeg;
        _tookFrom = _chosen?.source;
      }
    });
  }

  void _setCover(_Cover cover) => setState(() {
    _cover = cover;
    _newCover = null;
  });

  List<(String, TextEditingController, String)> _differs(Found f) => [
    for (final (label, c, value) in [
      ('название', _title, f.title),
      ('исполнителя', _artist, f.artist),
      ('альбом', _album, f.album),
      ('год', _year, f.year),
    ])
      if (value != null && value != c.text.trim()) (label, c, value),
  ];

  void _fail(String problem) => setState(() {
    _busy = false;
    _problem = problem;
  });

  String? _changed(TextEditingController c, String? was) => c.text.trim() == (was ?? '') ? null : c.text.trim();

  Future<void> _save() async {
    final year = _year.text.trim();
    if (year.isNotEmpty && !RegExp(r'^\d{4}$').hasMatch(year)) {
      setState(() => _problem = 'Год — четыре цифры');
      _tabs.animateTo(0);
      return;
    }
    final name = _name.text.trim();
    if (name.isEmpty || name.contains('/') || name.startsWith('.')) {
      setState(() => _problem = 'Имя файла не годится');
      _tabs.animateTo(2);
      return;
    }
    final title = _changed(_title, track.info.title);
    final artist = _changed(_artist, track.info.artist);
    final album = _changed(_album, track.info.album);
    final yearChange = _changed(_year, track.info.year);
    final cover = _newCover;
    final removeCover = _cover == _Cover.remove;
    final tags = title != null || artist != null || album != null || yearChange != null || _cover != _Cover.keep;
    setState(() {
      _busy = true;
      _problem = null;
    });
    // Телефон: одно окно системы «разрешить изменить» — на теги и имя сразу
    final noWrite = tags || name != _stem(track.path) ? await whyNoWrite([track.path]) : null;
    if (noWrite != null) {
      if (mounted) _fail('Файл не тронут: $noWrite');
      return;
    }
    if (tags) {
      var (written, why) = await _write(
        _enginePath,
        track.path,
        title: title,
        artist: artist,
        album: album,
        year: yearChange,
        cover: cover,
        removeCover: removeCover,
      );
      if (written == GainWrite.written) {
        try {
          await finishWrite(track.path);
        } on HalfWritten catch (e) {
          if (!mounted) return;
          _fail('Файл записан не до конца (${e.message}). Целая копия хранится в плеере и вернётся на место при следующем запуске');
          return;
        } on FileSystemException catch (e) {
          (written, why) = (GainWrite.failed, e.message);
        }
      }
      if (!mounted) return;
      if (written != GainWrite.written) {
        _fail(switch (written) {
          GainWrite.unsupported => 'В такой файл теги не пишутся (CAF, Ogg с FLAC)',
          GainWrite.readOnly => 'Файл защищён от записи',
          // Нет права — подсказка вместо английского текста системы; прочее — без повтора «файл не тронут» движка.
          _ when _denied(why) => 'Нет права менять файл, он не тронут',
          _ => 'Не записалось, файл не тронут: ${'$why'.replaceFirst('теги не записались (файл не тронут): ', '')}',
        });
        return;
      }
    }
    String? to;
    if (name != _stem(track.path)) {
      final target = '${folderOf(track.path)}/$name$_ext';
      try {
        await renameTrack(track.path, target);
        to = target;
      } on FileSystemException catch (e) {
        if (!mounted) return;
        // Свои отказы («такой файл уже есть», «система не сменила имя») приходят без osError — их текст и есть причина
        _fail('Теги записаны, а имя не сменилось: ${e.osError?.message ?? e.message}');
        widget.onSaved((from: track.path, to: null));
        return;
      }
    }
    widget.onSaved((from: track.path, to: to));
    if (_tookFrom case final source?) widget.lists?.setOrigin(to ?? track.path, source);
    if (mounted) Navigator.pop(context);
  }

  Widget _field(String label, TextEditingController c, String? suggested, {TextInputType? keyboard}) {
    final tone = Tone.of(context);
    final chosen = _chosen;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: c,
            keyboardType: keyboard,
            decoration: InputDecoration(labelText: label, border: const OutlineInputBorder(), isDense: true),
          ),
          if (chosen != null && suggested != null && suggested != c.text.trim())
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${chosen.source}: $suggested',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: tone.mute),
                  ),
                ),
                TextButton(onPressed: () => _take(c, suggested), child: const Text('взять')),
              ],
            ),
        ],
      ),
    );
  }

  Widget _preview(double size) {
    final tone = Tone.of(context);
    final picture = switch (_cover) {
      _Cover.keep => CoverImage(path: track.path, title: track.title, covers: widget.covers, size: size),
      _Cover.remove => DecoratedBox(
        decoration: BoxDecoration(color: tone.hover, borderRadius: BorderRadius.circular(12)),
        child: Center(
          child: Text('Без обложки', style: TextStyle(color: tone.mute)),
        ),
      ),
      _Cover.set => ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Image.memory(_newCover!, fit: BoxFit.cover),
      ),
    };
    return SizedBox.square(dimension: size, child: picture);
  }

  Widget _tagsTab(bool wide) {
    final tone = Tone.of(context);
    final chosen = _chosen;
    final origin = widget.lists?.originOf(track.path);
    final fields = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (origin != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              'Теги из ${origin.source}, ${longDate(origin.at)}',
              style: TextStyle(fontSize: 12, color: tone.mute),
            ),
          ),
        _field('Название', _title, chosen?.title),
        _field('Исполнитель', _artist, chosen?.artist),
        _field('Альбом', _album, chosen?.album),
        SizedBox(width: 140, child: _field('Год', _year, chosen?.year, keyboard: TextInputType.number)),
      ],
    );
    if (wide) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: SingleChildScrollView(padding: const EdgeInsets.fromLTRB(20, 20, 12, 20), child: fields),
          ),
          VerticalDivider(width: 1, color: tone.line),
          Expanded(
            child: SingleChildScrollView(padding: const EdgeInsets.fromLTRB(12, 20, 20, 20), child: _catalog(context)),
          ),
        ],
      );
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [fields, const SizedBox(height: 4), _catalog(context)],
      ),
    );
  }

  Widget _coverTab(bool wide) {
    final tone = Tone.of(context);
    final fromCatalog = _chosen?.cover != null;
    return LayoutBuilder(
      builder: (context, box) {
        final side = (box.maxWidth - 32).clamp(120.0, wide ? 280.0 : 320.0);
        return SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              _preview(side),
              const SizedBox(height: 16),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  OutlinedButton.icon(
                    onPressed: _busy ? null : _pickCover,
                    icon: const GlyphIcon(Glyph.image, size: 18),
                    label: const Text('Своя…'),
                  ),
                  if (fromCatalog)
                    OutlinedButton.icon(
                      onPressed: _busy ? null : _takeCover,
                      icon: const GlyphIcon(Glyph.globeSearch, size: 18),
                      label: Text('Из ${_chosen!.source}'),
                    ),
                  if (_cover != _Cover.remove)
                    OutlinedButton.icon(
                      onPressed: _busy ? null : () => _setCover(_Cover.remove),
                      icon: const GlyphIcon(Glyph.trash, size: 18),
                      label: const Text('Убрать'),
                    ),
                  if (_cover != _Cover.keep)
                    TextButton(
                      onPressed: _busy ? null : () => _setCover(_Cover.keep),
                      child: const Text('Вернуть как было'),
                    ),
                ],
              ),
              if (!fromCatalog)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    'Обложка из каталога — найдите оригинал на вкладке «Теги»',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12, color: tone.mute),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _fileTab() {
    final tone = Tone.of(context);
    final seconds = track.info.seconds;
    final facts = [
      ('Папка', '${folderOf(track.path)}/'),
      ('Формат', _ext.replaceFirst('.', '').toUpperCase()),
      if (track.size > 0) ('Размер', bytesLabel(track.size)),
      if (seconds != null) ('Длительность', clock(seconds)),
    ];
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _name,
            decoration: InputDecoration(
              labelText: 'Имя файла',
              suffixText: _ext,
              border: const OutlineInputBorder(),
              isDense: true,
            ),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: () => _name.text = nameByTags(_artist.text, _title.text),
              icon: const GlyphIcon(Glyph.wand, size: 18),
              label: const Text('По тегам'),
            ),
          ),
          const SizedBox(height: 8),
          for (final (k, v) in facts)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 110,
                    child: Text(k, style: TextStyle(color: tone.mute)),
                  ),
                  Expanded(child: SelectableText(v)),
                ],
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final wide = !onPhone && MediaQuery.sizeOf(context).width >= 720;
    final problem = _problem;
    final frame = Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 8, 12, 4),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Закрыть',
                onPressed: _busy ? null : () => Navigator.pop(context),
                icon: const GlyphIcon(Glyph.close),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      track.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: tone.fg),
                    ),
                    Text('Изменить трек', style: TextStyle(fontSize: 12, color: tone.mute)),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _busy ? null : _save,
                child: _busy ? const Spinner(size: 16) : const Text('Сохранить'),
              ),
            ],
          ),
        ),
        TabBar(
          controller: _tabs,
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          padding: const EdgeInsets.only(left: 8),
          labelPadding: const EdgeInsets.symmetric(horizontal: 12),
          tabs: const [
            Tab(text: 'Теги'),
            Tab(text: 'Обложка'),
            Tab(text: 'Файл'),
          ],
        ),
        Expanded(
          // Вкладки только нажатием: смахивание вбок перехватывало выделение текста в поле.
          child: TabBarView(
            controller: _tabs,
            physics: const NeverScrollableScrollPhysics(),
            children: [_tagsTab(wide), _coverTab(wide), _fileTab()],
          ),
        ),
        if (problem != null)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: tone.line)),
            ),
            child: Text(problem, style: TextStyle(color: tone.bad)),
          ),
      ],
    );
    if (onPhone) return Scaffold(body: SafeArea(child: frame));
    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: SizedBox(
        width: wide ? 760 : 520,
        height: 620,
        child: Glass(child: frame),
      ),
    );
  }

  Widget _catalog(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final found = _found;
    final chosen = _chosen;
    final query = _title.text.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Flexible(
              child: OutlinedButton.icon(
                onPressed: _searching || _busy ? null : _search,
                icon: const GlyphIcon(Glyph.globeSearch, size: 18),
                label: const Text('Найти оригинал в каталогах'),
              ),
            ),
            if (_searching) ...[const SizedBox(width: 12), const Spinner()],
          ],
        ),
        if (found == null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              '$_catalogs: название, альбом, год и обложка оригинала. Выбор сам ничего не меняет.',
              style: TextStyle(fontSize: 12, color: Tone.of(context).mute),
            ),
          ),
        if (found != null && found.isEmpty)
          Padding(padding: const EdgeInsets.only(top: 8), child: Text('В $_catalogs не нашлось')),
        if (found != null && found.isNotEmpty && found.every((f) => f.isRemix) && !remixWord.hasMatch(query))
          const Padding(padding: EdgeInsets.only(top: 8), child: Text('В каталогах только ремиксы и переделки')),
        if (found != null)
          for (final f in found)
            ListTile(
              dense: true,
              selected:
                  chosen != null && f.title == chosen.title && f.source == chosen.source && f.album == chosen.album,
              leading: SizedBox.square(
                dimension: 40,
                child: f.thumb == null
                    ? const GlyphIcon(Glyph.album)
                    : Image.network(f.thumb!, errorBuilder: (_, _, _) => const GlyphIcon(Glyph.album)),
              ),
              title: Text('${f.title} — ${f.artist}', maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text(
                [f.album, f.year, f.source].whereType<String>().join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Net.shops && f.page != null
                  ? IconButton(
                      tooltip: 'Где купить',
                      icon: const GlyphIcon(Glyph.store),
                      onPressed: () => openOutside(Uri.parse(f.page!)),
                    )
                  : null,
              onTap: () => _choose(f),
            ),
        if (chosen != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (chosen.cover != null)
                  TextButton(onPressed: _busy ? null : _takeCover, child: const Text('Взять обложку')),
                if (_differs(chosen) case final differs when differs.isNotEmpty)
                  FilledButton.tonal(
                    onPressed: () {
                      for (final (_, c, value) in differs) {
                        _take(c, value);
                      }
                    },
                    child: Text('Взять всё: заменит ${differs.map((d) => d.$1).join(', ')}'),
                  ),
                Text('Выбор сам ничего не меняет', style: TextStyle(color: scheme.onSurfaceVariant)),
              ],
            ),
          ),
      ],
    );
  }
}

String longDate(DateTime d) => '${d.day} ${monthsGenitive[d.month - 1]} ${d.year}';

/// Поиск, начатый человеком: не ответил ни один каталог — так и сказать.
Future<List<Found>> _strictCatalogs(String query) => searchCatalogs(query, strict: true);
