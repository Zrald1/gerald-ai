import 'dart:async';
import 'dart:typed_data';

import 'audio_playback_service.dart';

/// Streaming 16 kHz -> 24 kHz linear resampler for mono PCM16.
///
/// The microphone (`record` 7.2.0) captures 16 kHz PCM16 while Muse Realtime
/// Voice wants 24 kHz PCM16, so every captured block is resampled before it is
/// base64-encoded into an `input_audio_buffer.append` event.
///
/// Like `resampleLinear` in `wakekit_pipeline.dart` this is plain linear
/// interpolation — fine for speech input. Unlike that helper it carries the
/// fractional read position and the last sample across blocks, so a stream of
/// blocks resamples as one continuous signal instead of restarting the phase at
/// every block boundary.
class StreamingPcm16Resampler {
  StreamingPcm16Resampler({this.inRate = 16000, this.outRate = 24000});

  final int inRate;
  final int outRate;

  double _pos = 0;
  double _tail = 0;
  bool _hasTail = false;

  /// Resamples one PCM16 little-endian mono block.
  Uint8List convert(Uint8List pcm16) {
    if (inRate == outRate || pcm16.lengthInBytes < 2) return pcm16;
    final inSamples = pcm16.lengthInBytes ~/ 2;
    final data = ByteData.sublistView(pcm16);
    final samples = Float64List(inSamples);
    for (var i = 0; i < inSamples; i++) {
      samples[i] = data.getInt16(i * 2, Endian.little).toDouble();
    }
    final ratio = inRate / outRate;
    final out = <int>[];
    var pos = _pos;
    double at(int index) {
      if (index < 0) return _hasTail ? _tail : samples[0];
      if (index >= inSamples) return samples[inSamples - 1];
      return samples[index];
    }

    while (pos <= inSamples - 1) {
      final idx = pos.floor();
      final frac = pos - idx;
      final a = at(idx);
      final b = at(idx + 1);
      var value = a + frac * (b - a);
      if (value > 32767) value = 32767;
      if (value < -32768) value = -32768;
      out.add(value.round());
      pos += ratio;
    }
    // `pos` is now relative to the next block's start, where index -1 is the
    // last sample of this block.
    _pos = pos - inSamples;
    _tail = samples[inSamples - 1];
    _hasTail = true;

    final bytes = Uint8List(out.length * 2);
    final outData = ByteData.sublistView(bytes);
    for (var i = 0; i < out.length; i++) {
      outData.setInt16(i * 2, out[i], Endian.little);
    }
    return bytes;
  }

  void reset() {
    _pos = 0;
    _tail = 0;
    _hasTail = false;
  }
}

/// Wraps raw mono PCM16 in a 44-byte RIFF/WAVE header.
///
/// Used because raw PCM streaming is not available through the installed
/// `audioplayers` 6.8.1 (`BytesSource` spills the bytes to a temp file and
/// hands it to the platform media player), so each playback chunk is a small
/// self-contained WAV.
Uint8List wavFromPcm16(Uint8List pcm, {required int sampleRate}) {
  final dataSize = pcm.lengthInBytes;
  final header = ByteData(44);
  void writeAscii(int offset, String text) {
    for (var i = 0; i < text.length; i++) {
      header.setUint8(offset + i, text.codeUnitAt(i));
    }
  }

  writeAscii(0, 'RIFF');
  header.setUint32(4, 36 + dataSize, Endian.little);
  writeAscii(8, 'WAVE');
  writeAscii(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little); // PCM
  header.setUint16(22, 1, Endian.little); // mono
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, sampleRate * 2, Endian.little); // byte rate
  header.setUint16(32, 2, Endian.little); // block align
  header.setUint16(34, 16, Endian.little); // bits per sample
  writeAscii(36, 'data');
  header.setUint32(40, dataSize, Endian.little);

  final wav = Uint8List(44 + dataSize);
  wav.setRange(0, 44, header.buffer.asUint8List());
  wav.setRange(44, 44 + dataSize, pcm);
  return wav;
}

/// Sink the realtime session hands reply audio to.
abstract class MuseRealtimePlaybackSink {
  /// Plays one PCM16 chunk at [sampleRate]. The returned future completes when
  /// the chunk has finished playing (or was dropped by [stop]).
  Future<void> playPcm16(Uint8List pcm, {required int sampleRate});

  /// Stops playback immediately and drops anything still queued.
  Future<void> stop();

  Future<void> dispose();
}

/// Chunked-WAV sink over the existing [VoicePlaybackService].
///
/// DECISION: `audioplayers` 6.8.1 cannot stream raw PCM (its `BytesSource`
/// writes a temp file and plays it through the platform media player), so the
/// session flushes buffered reply PCM as short WAV chunks (~0.5 s) and this
/// sink plays them strictly in order. That keeps latency close to streaming
/// while reusing the existing, proven playback path.
class VoicePlaybackChunkSink implements MuseRealtimePlaybackSink {
  VoicePlaybackChunkSink(this._playback);

  final VoicePlaybackService _playback;

  int _generation = 0;
  Future<void> _chain = Future<void>.value();

  /// Bumped whenever the session is stopped/interrupted; chunks started before
  /// the bump are dropped instead of played.
  Future<void> stop() async {
    // Bump BEFORE stopping the player: any chunk still queued behind the
    // chain (or already awaiting playback) sees the new generation and drops,
    // so nothing unplayed leaks out after an interruption.
    _generation++;
    await _playback.stop();
  }

  @override
  Future<void> playPcm16(Uint8List pcm, {required int sampleRate}) {
    if (pcm.isEmpty) return Future<void>.value();
    final generation = _generation;
    final wav = wavFromPcm16(pcm, sampleRate: sampleRate);
    final nominal = Duration(
      microseconds: (pcm.lengthInBytes / (sampleRate * 2) * 1e6).round(),
    );
    _chain = _chain.then((_) async {
      if (generation != _generation) return;
      final played = Completer<void>();
      // `onDone` completes too: a fake (or a closed) playback service ends its
      // completion stream instead of emitting, and that must not park the
      // queue on the timeout path.
      final sub = _playback.completions.listen(
        (_) {
          if (!played.isCompleted) played.complete();
        },
        onDone: () {
          if (!played.isCompleted) played.complete();
        },
      );
      try {
        await _playback.playWav(wav);
        await played.future.timeout(
          nominal + const Duration(seconds: 3),
          onTimeout: () {},
        );
      } catch (_) {
        // A failed chunk must never jam the queue.
      } finally {
        await sub.cancel();
      }
    });
    return _chain;
  }

  @override
  Future<void> dispose() => stop();
}
