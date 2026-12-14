import 'dart:async' show Completer, Timer, unawaited;
import 'dart:convert' show utf8;
import 'dart:io' show Directory, File, FileSystemException;
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/foundation.dart' show ValueListenable, listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show OffsetLayer, RenderProxyBox, ScrollCacheExtent;
import 'package:flutter/services.dart';

import 'carry.dart' show Keeper;
import 'data.dart';
import 'discord.dart';
import 'drop.dart';
import 'edit.dart';
import 'engine.dart' show CoverReader;
import 'glyphs.dart' as glyphs;
import 'journal.dart' show trouble;
import 'kit.dart';
import 'library.dart';
import 'lists.dart';
import 'look.dart';
import 'playback.dart';
import 'playing.dart';
import 'settings.dart';
import 'update.dart' show Urgency;
import 'updates.dart';
import 'side.dart';
import 'trash.dart';
import 'window.dart';
import 'shapes.dart';

/// Главное окно; части — в `home/`.

part 'home/covers.dart';
part 'home/order.dart';
part 'home/home.dart';
part 'home/mini.dart';
part 'home/views.dart';
part 'home/bar.dart';
part 'home/notes.dart';
part 'home/keys.dart';
