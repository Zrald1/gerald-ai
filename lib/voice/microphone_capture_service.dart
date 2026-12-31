import 'dart:typed_data';

import 'package:record/record.dart';

/// Thin wrapper around the `record` plugin configured for AssemblyAI's
/// preferred realtime input: mono 16 kHz little-endian PCM16.
class MicrophoneCaptureService {
  MicrophoneCaptureService({AudioRecorder? recorder})
    : _recorder = recorder ?? AudioRecorder();

  final AudioRecorder _recorder;

  /// Opens the 16 kHz mono PCM16 stream.
  ///
  /// [device] selects one capture endpoint (`RecordConfig.device`); when it is
  /// `null` the system default device is used, which is what every speech-to-
  /// text call does. Only the wake-listener retry path ever pins a device.
  Future<Stream<Uint8List>> startPcm16Stream({InputDevice? device}) async {
    final permitted = await _recorder.hasPermission();
    if (!permitted) {
      throw StateError(
        'Microphone permission is unavailable. Enable microphone access for Gerald in Windows Privacy settings.',
      );
    }
    return _recorder.startStream(
      RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 16000,
        numChannels: 1,
        device: device,
        autoGain: true,
        echoCancel: true,
        noiseSuppress: true,
        streamBufferSize: 1600,
      ),
    );
  }

  /// Lists the capture endpoints the platform reports (`record` 7.2.0
  /// `AudioRecorder.listInputDevices`). Throws like the recorder does; the
  /// wake-listener service turns a throw into an empty, logged result.
  Future<List<InputDevice>> availableInputDevices() =>
      _recorder.listInputDevices();

  Future<void> stop() async {
    try {
      await _recorder.stop();
    } catch (_) {
      // Stopping an already-stopped recorder is not useful noise for the user.
    }
  }

  Future<void> dispose() async {
    await stop();
    await _recorder.dispose();
  }
}
