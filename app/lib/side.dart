import 'dart:async' show Timer;
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'catalog.dart';
import 'edit.dart';
import 'engine.dart' show readCoverFile, shrinkCover;
import 'journal.dart' show trouble;
import 'glyphs.dart' as glyphs;
import 'kit.dart';
import 'library.dart';
import 'lists.dart';
import 'playback.dart';
import 'playing.dart';
import 'portal.dart';
import 'screen.dart';
import 'window.dart';
import 'shapes.dart';

/// Боковая панель и меню трека; части — в `side/`.

part 'side/menu.dart';
part 'side/panel.dart';
part 'side/rows.dart';
