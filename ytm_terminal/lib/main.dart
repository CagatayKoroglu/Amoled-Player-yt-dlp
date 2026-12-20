import 'dart:io';

import 'package:flutter/material.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';

import 'screens/terminal_player_screen.dart';
import 'services/player_controller.dart';
import 'theme/terminal_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  if (Platform.isWindows || Platform.isLinux) {
    JustAudioMediaKit.ensureInitialized();
  }

  final controller = PlayerController();
  await controller.init();

  runApp(YtmTerminalApp(controller: controller));
}

class YtmTerminalApp extends StatelessWidget {
  final PlayerController controller;

  const YtmTerminalApp({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'YTM Terminal',
      debugShowCheckedModeBanner: false,
      theme: TerminalTheme.build(),
      home: TerminalPlayerScreen(controller: controller),
    );
  }
}
