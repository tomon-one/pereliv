part of '../screen.dart';

/// Откуда брать обложку файла (в окне — движок в фоновом потоке).
typedef CoverLoader = Future<Uint8List?> Function(String path);

/// Прочитанные обложки: миниатюры и целые порознь, целые тяжёлые.
class Covers {
  Covers(CoverLoader load, {CoverLoader? thumb, Future<Uint8List?> Function(String path, int side)? sized})
    : _full = _Shelf(load, 24, 4 << 20),
      _thumbs = _Shelf(thumb ?? load, 200, 2 << 20),
      _sized = sized == null
          ? null
          : _Shelf((key) {
              final at = key.indexOf('|');
              return sized(key.substring(at + 1), int.parse(key.substring(0, at)));
            }, 300, 6 << 20, share: true);

  final _Shelf _full;
  final _Shelf _thumbs;
  final _Shelf? _sized;

  /// Сторона миниатюры, точки: показ крупнее — целая обложка.
  static const thumbSide = CoverReader.thumbSide;

  /// Размер для фоновой подготовки до следующей разметки сетки.
  int gridSide = thumbSide;

  Future<Uint8List?> of(String path) => _full.of(path);

  Future<Uint8List?> thumb(String path) => _thumbs.of(path);

  /// Миниатюра ровно в [side] точек: Flutter сам ужимает мыльно, движок чётко.
  Future<Uint8List?> sized(String path, int side) => _sized?.of('$side|$path') ?? thumb(path);

  /// Прочитана ли уже: да — байты (или null — обложки нет); нет — не прочитана.
  ({Uint8List? bytes})? ready(String path, {int? side}) =>
      side != null && _sized != null ? _sized.ready('$side|$path') : _full.ready(path);

  void forget(String path) {
    _full.forget(path);
    _thumbs.forget(path);
    _sized?.forgetWhere((key) => key.endsWith('|$path'));
  }

  void clear() {
    _full.clear();
    _thumbs.clear();
    _sized?.clear();
  }
}

class _Shelf {
  _Shelf(this._load, this._keep, this._limit, {this.share = false});

  final bool share;
  final CoverLoader _load;
  final int _keep;
  final int _limit;
  int _bytes = 0;
  // Словарь Dart помнит порядок вставки — первым уходит самый давний
  final _cache = <String, Future<Uint8List?>>{};

  /// Прочитанные — чтобы строка показала обложку сразу, без кадра заглушки.
  final _ready = <String, Uint8List?>{};

  Future<Uint8List?> of(String path) {
    final hit = _cache.remove(path);
    late final Future<Uint8List?> future;
    future =
        hit ??
        _load(path).then((bytes) {
          // Вытеснен, пока читался, — байты не копятся в готовых
          if (!identical(_cache[path], future)) return bytes;
          // У MemoryImage ключом служит сам буфер. Одинаковые миниатюры
          // одного альбома Flutter декодирует и хранит один раз.
          if (share && bytes != null) {
            for (final ready in _ready.values) {
              if (listEquals(ready, bytes)) {
                bytes = ready;
                break;
              }
            }
          }
          _ready[path] = bytes;
          _bytes += bytes?.lengthInBytes ?? 0;
          // При позднем ответе пропускаем ещё читающиеся обложки. Одну крупную
          // оставляем, чтобы не перечитывать её при каждом обновлении окна.
          while (!onPhone && _bytes > _limit && _ready.length > 1) {
            forget(_cache.keys.firstWhere(_ready.containsKey));
          }
          return bytes;
        });
    _cache[path] = future;
    if (_cache.length > _keep) forget(_cache.keys.first);
    return future;
  }

  ({Uint8List? bytes})? ready(String path) => _ready.containsKey(path) ? (bytes: _ready[path]) : null;

  void forget(String path) {
    _cache.remove(path);
    _bytes -= _ready.remove(path)?.lengthInBytes ?? 0;
  }

  void forgetWhere(bool Function(String key) test) {
    for (final key in _cache.keys.where(test).toList()) {
      forget(key);
    }
  }

  void clear() {
    _cache.clear();
    _ready.clear();
    _bytes = 0;
  }
}

/// Обложка трека; пока читается или если её нет — спокойная заглушка.
class CoverImage extends StatelessWidget {
  const CoverImage({super.key, required this.path, required this.covers, required this.size, this.title});

  final String path;

  /// Нет — обложки не читаются (проверки, окна без них): квадрат с буквой.
  final Covers? covers;

  /// Самая большая сторона на экране — по ней картинка уменьшается при чтении.
  final double size;

  final String? title;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final waiting = ColoredBox(color: scheme.surfaceContainerHighest);
    final none = NoCover(title: title ?? fileName(path), size: size);
    final ratio = MediaQuery.devicePixelRatioOf(context);
    final covers = this.covers;
    return ClipRRect(
      borderRadius: BorderRadius.circular(size <= 48 ? 6 : 8),
      child: covers == null
          ? none
          : LayoutBuilder(
              builder: (context, box) {
                // Настоящая сторона на экране, а не заявленная: сетка тянет карточки
                final shown = box.biggest.isFinite ? box.biggest.shortestSide : size;
                final pixels = (shown * ratio).round();
                final small = pixels <= Covers.thumbSide;
                return _Cover(
                  path: path,
                  covers: covers,
                  side: small ? pixels : null,
                  size: small || onPhone ? size : math.min(size, (pixels / 64).ceil() * 64 / ratio),
                  none: none,
                  waiting: waiting,
                );
              },
            ),
    );
  }
}

class _Cover extends StatefulWidget {
  const _Cover({
    required this.path,
    required this.covers,
    required this.side,
    required this.size,
    required this.none,
    required this.waiting,
  });

  final String path;
  final Covers covers;
  final int? side;
  final double size;
  final Widget none;
  final Widget waiting;

  @override
  State<_Cover> createState() => _CoverState();
}

class _CoverState extends State<_Cover> {
  /// Картинка уже на экране: её замена (перечитана, другой размер) не мигает.
  bool _shown = false;

  @override
  void didUpdateWidget(_Cover old) {
    super.didUpdateWidget(old);
    if (old.path != widget.path) _shown = false;
  }

  @override
  Widget build(BuildContext context) {
    final covers = widget.covers;
    final path = widget.path;
    final side = widget.side;
    return FutureBuilder<Uint8List?>(
      key: ValueKey(path),
      future: side != null ? covers.sized(path, side) : covers.of(path),
      initialData: covers.ready(path, side: side)?.bytes,
      builder: (context, snap) {
        final bytes = snap.data;
        final known = covers.ready(path, side: side) != null;
        if (bytes == null) return snap.connectionState == ConnectionState.done || known ? widget.none : widget.waiting;
        return Image.memory(
          bytes,
          fit: BoxFit.cover,
          // Уменьшить при расшифровке: миниатюрой может лежать исходный файл.
          cacheWidth: side ?? (widget.size * MediaQuery.devicePixelRatioOf(context)).round(),
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => widget.none,
          frameBuilder: (context, child, frame, sync) {
            if (side != null && !onPhone) return child;
            if (sync || _shown) {
              _shown = true;
              return child;
            }
            if (frame != null) _shown = true;
            return AnimatedOpacity(
              opacity: frame == null ? 0 : 1,
              duration: const Duration(milliseconds: 180),
              child: child,
            );
          },
        );
      },
    );
  }
}

/// Трек без обложки: цветной квадрат с первой буквой.
class NoCover extends StatelessWidget {
  const NoCover({super.key, required this.title, required this.size});

  final String title;
  final double size;

  static Color colorOf(String title, Brightness brightness) {
    var hash = 0x811C9DC5;
    for (final unit in title.toLowerCase().codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0xFFFFFFFF;
    }
    final dark = brightness == Brightness.dark;
    return HSLColor.fromAHSL(1, (hash % 360).toDouble(), 0.45, dark ? 0.32 : 0.62).toColor();
  }

  @override
  Widget build(BuildContext context) {
    final letter = title.characters.firstWhere(
      (c) => c.trim().isNotEmpty && !RegExp(r'[\p{P}\p{S}]', unicode: true).hasMatch(c),
      orElse: () => '♪',
    );
    return ColoredBox(
      color: colorOf(title, Theme.of(context).brightness),
      // Буква — от настоящей стороны на экране: заявленная у большой обложки больше показанной
      child: LayoutBuilder(
        builder: (context, box) {
          final shown = box.biggest.isFinite ? box.biggest.shortestSide : size;
          return Center(
            child: Text(
              letter.toUpperCase(),
              style: TextStyle(
                fontSize: shown * 0.42,
                fontWeight: FontWeight.w600,
                color: Colors.white.withValues(alpha: 0.9),
              ),
            ),
          );
        },
      ),
    );
  }
}
