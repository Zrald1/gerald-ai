import 'dart:typed_data';

/// Re-chunks arbitrary microphone byte blocks into fixed-size PCM frames.
///
/// AssemblyAI accepts 20–1000 ms per binary frame. At 16 kHz mono PCM16,
/// 50 ms is 800 samples or 1600 bytes, so the default frame is valid and
/// small enough for responsive live transcription.
class PcmChunker {
  PcmChunker({this.frameBytes = defaultFrameBytes})
    : assert(frameBytes > 0);

  static const int sampleRate = 16000;
  static const int bytesPerSample = 2;
  static const int defaultFrameBytes = 1600; // 50 ms at 16 kHz mono PCM16.

  final int frameBytes;
  final BytesBuilder _pending = BytesBuilder(copy: false);
  int _pendingBytes = 0;

  List<Uint8List> add(Uint8List bytes) {
    if (bytes.isEmpty) return const [];
    _pending.add(bytes);
    _pendingBytes += bytes.length;
    final output = <Uint8List>[];
    var buffered = _pending.takeBytes();
    var consumed = 0;
    while (_pendingBytes - consumed >= frameBytes) {
      output.add(Uint8List.fromList(buffered.sublist(consumed, consumed + frameBytes)));
      consumed += frameBytes;
    }
    final remaining = _pendingBytes - consumed;
    if (remaining > 0) {
      _pending.add(buffered.sublist(consumed, consumed + remaining));
    }
    _pendingBytes = remaining;
    return output;
  }

  /// Returns any trailing partial frame. By default it is not zero-padded,
  /// because padding adds a short silence artifact at the end of speech.
  Uint8List? flush() {
    if (_pendingBytes == 0) return null;
    final bytes = _pending.takeBytes();
    _pendingBytes = 0;
    return bytes;
  }

  void reset() {
    _pending.clear();
    _pendingBytes = 0;
  }
}
