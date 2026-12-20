/// Represents a playable audio track from YouTube or YouTube Music.
class Track {
  final String videoId;
  final String title;
  final String artist;
  final String? artistId;
  final int? durationSeconds;
  final String sourceType;

  const Track({
    required this.videoId,
    required this.title,
    required this.artist,
    this.artistId,
    this.durationSeconds,
    this.sourceType = 'SONG',
  });

  /// Formats [seconds] into `MM:SS` or `HH:MM:SS` for terminal display.
  static String formatDuration(int? seconds) {
    if (seconds == null || seconds <= 0) return '--:--';
    final hours = seconds ~/ 3600;
    final mins = (seconds % 3600) ~/ 60;
    final secs = seconds % 60;
    final mm = mins.toString().padLeft(2, '0');
    final ss = secs.toString().padLeft(2, '0');
    if (hours > 0) {
      return '${hours.toString().padLeft(2, '0')}:$mm:$ss';
    }
    return '$mm:$ss';
  }

  String get formattedDuration => formatDuration(durationSeconds);

  Map<String, dynamic> toMap() => {
        'videoId': videoId,
        'title': title,
        'artist': artist,
        'durationSeconds': durationSeconds,
        'sourceType': sourceType,
      };

  factory Track.fromMap(Map<String, dynamic> map) {
    return Track(
      videoId: map['videoId'] as String,
      title: map['title'] as String,
      artist: map['artist'] as String,
      artistId: map['artistId'] as String?,
      durationSeconds: map['durationSeconds'] as int?,
      sourceType: (map['sourceType'] as String?) ?? 'SONG',
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is Track &&
          runtimeType == other.runtimeType &&
          videoId == other.videoId;

  @override
  int get hashCode => videoId.hashCode;
}
