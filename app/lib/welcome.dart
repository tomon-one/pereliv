import 'package:flutter/material.dart';

import 'kit.dart';

/// Показывать приветствие при каждом запуске — проверочная сборка (`--dart-define=PERELIV_WELCOME=true`).
const welcomeAlways = bool.fromEnvironment('PERELIV_WELCOME');

/// Приветствие первого запуска: коротко о плеере и (телефон) какие права сейчас спросит система. Закрыли любым способом — как после кнопки.
/// [sdk] — версия Android: до 13 система спрашивает одно окно про файлы, а про уведомления не спрашивает.
Future<void> showWelcome(BuildContext context, {int sdk = 0}) async {
  Notes.instance.waiting = true;
  try {
    await openWindow<void>(context, (context) => _Welcome(sdk));
  } finally {
    Notes.instance.waiting = false;
  }
}

class _Welcome extends StatelessWidget {
  const _Welcome(this.sdk);

  final int sdk;

  @override
  Widget build(BuildContext context) {
    final tone = Tone.of(context);
    final text = TextStyle(fontSize: 14, height: 20 / 14, color: tone.fg);
    final why = TextStyle(fontSize: 13, height: 18 / 13, color: tone.mute);
    Widget right(String name, String what) => Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: '$name — ',
              style: text.copyWith(fontWeight: FontWeight.w600),
            ),
            TextSpan(text: what, style: why),
          ],
        ),
      ),
    );
    return GlassWindow(
      width: 440,
      action: FilledButton(onPressed: () => Navigator.pop(context), child: Text(onPhone ? 'Дать доступ' : 'Начать')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Caption('Перелив', top: 0),
            Text('Плеер для музыки из своих файлов: библиотека, плейлисты, избранное и темы.', style: text),
            const SizedBox(height: 6),
            Text(
              'Меню трека — ${onPhone ? 'долгое нажатие' : 'правая кнопка мыши'}. Настройки — шестерёнка ${onPhone ? 'сверху' : 'внизу слева'}.',
              style: why,
            ),
            if (onPhone) ...[
              const SizedBox(height: 14),
              // До Android 13 (или версия не узналась) — одно окно «фото и медиа», уведомления не спрашиваются
              if (sdk >= 33) ...[
                Text('Сейчас система спросит разрешения:', style: text),
                right('Музыка и аудио', 'поиск и воспроизведение треков'),
                right('Фото и видео', 'обложки из папок альбомов. Можно отказать'),
                right('Уведомления', 'управление с экрана блокировки'),
              ] else ...[
                Text('Сейчас система спросит разрешение:', style: text),
                right('Фото и медиа', 'найти и играть музыку; фото плеер не читает, так окно называет система'),
              ],
            ],
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }
}
