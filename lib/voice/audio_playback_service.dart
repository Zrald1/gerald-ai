import 'dart:async';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';

/// Plays assistant speech returned as WAV bytes.
class VoicePlaybackService {
  VoicePlaybackService({
    AudioPlayer? player,
    Stream<Duration>? positions,
    Stream<Duration>? durations,
  }) : _player = player,
       _positions = positions,
       _durations = durations;

  /// Underlying player, created on FIRST USE.
  ///
  /// Constructing an [AudioPlayer] talks to the native plugin immediately
  /// (`xyz.luan/audioplayers.global`), so a test that only injects the two
  /// progress streams must never trigger it. Production passes nothing and the
  /// player is created as soon as the controller reads [completions] or plays.
  AudioPlayer? _player;

  /// Test seams: a real [AudioPlayer] needs a platform channel, so a unit test
  /// can inject the two progress streams directly. Production leaves both null
  /// and the getters delegate to the player.
  final Stream<Duration>? _positions;
  final Stream<Duration>? _durations;

  AudioPlayer get _ensurePlayer => _player ??= AudioPlayer();

  Stream<void> get completions => _ensurePlayer.onPlayerComplete;

  /// Playback position ticks from the underlying player.
  ///
  /// audioplayers only emits these while playing (its position updater is
  /// started by `resume()` and stopped on stop/pause/completion), so an empty
  /// or silent stream outside `speaking` is expected.
  Stream<Duration> get positions => _positions ?? _ensurePlayer.onPositionChanged;

  /// Audio duration, emitted once the player knows it (after the source is
  /// set). Emits nothing when the duration never arrives — callers must treat
  /// "no duration" as "do not scroll".
  Stream<Duration> get durations => _durations ?? _ensurePlayer.onDurationChanged;

  Future<void> playWav(Uint8List bytes) {
    return _ensurePlayer.play(BytesSource(bytes, mimeType: 'audio/wav'));
  }

  Future<void> stop() async {
    // Nothing was ever played when no player exists yet.
    final player = _player;
    if (player == null) return;
    await player.stop();
  }

  Future<void> dispose() async {
    final player = _player;
    _player = null;
    if (player == null) return;
    await player.dispose();
  }
}
