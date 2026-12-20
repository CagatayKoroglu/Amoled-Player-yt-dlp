import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ytm_terminal/models/track.dart';
import 'package:ytm_terminal/theme/terminal_theme.dart';

void main() {
  group('Track model', () {
    test('formats durations cleanly', () {
      expect(Track.formatDuration(null), '--:--');
      expect(Track.formatDuration(0), '--:--');
      expect(Track.formatDuration(65), '01:05');
      expect(Track.formatDuration(3661), '01:01:01');
    });

    test('serializes and deserializes round-trip', () {
      const track = Track(
        videoId: 'abc123',
        title: 'Midnight Terminal',
        artist: 'Synth Artist',
        durationSeconds: 215,
        sourceType: 'SONG',
      );
      final restored = Track.fromMap(track.toMap());
      expect(restored, track);
      expect(restored.title, 'Midnight Terminal');
      expect(restored.artist, 'Synth Artist');
      expect(restored.durationSeconds, 215);
      expect(restored.formattedDuration, '03:35');
    });
  });

  group('TerminalTheme', () {
    test('uses pure AMOLED black background', () {
      final theme = TerminalTheme.build();
      expect(theme.scaffoldBackgroundColor, const Color(0xFF000000));
      expect(theme.colorScheme.surface, const Color(0xFF000000));
    });
  });
}
