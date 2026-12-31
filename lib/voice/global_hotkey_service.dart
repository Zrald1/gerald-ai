import 'dart:ffi';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';

/// Receives native global-hotkey notifications and probes Caps Lock state.
///
/// The Windows runner owns the native plumbing: `RegisterHotKey` for Ctrl+1 and
/// a `WH_KEYBOARD_LL` hook for Caps Lock, because those APIs must be attached
/// to the native window/message loop. This Dart service listens to the method
/// channel and reports the current Caps Lock key state.
///
/// The hook swallows the physical Caps Lock events so Windows never toggles on
/// the Gerald hold, and it tracks the down/up cycle for us:
///  * `capsLockPressed`  - the physical key went down (sent once per press);
///  * `capsLockReleased` - the physical key came back up.
/// After the first of those native events the hook state is authoritative.
/// Before it, the service falls back to probing `GetAsyncKeyState` so a
/// non-Windows host or a runner without the hook still behaves as before.
///
/// The native side decides when a press was a plain Caps Lock tap to replay
/// versus a hold-to-talk gesture, using the same 500 ms threshold as the hold
/// timer in `lib/app.dart` (`kCapsLockHoldThresholdMs` in the runner). Keep the
/// two aligned.
class GlobalHotkeyService {
  static const String channelName = 'gerald/global_hotkeys';
  static const int vkCapital = 0x14;

  GlobalHotkeyService({
    bool Function(int virtualKey)? physicalKeyState,
  }) : _physicalKeyState = physicalKeyState ?? _Win32KeyState.isDown;

  final MethodChannel _channel = const MethodChannel(channelName);
  final bool Function(int virtualKey) _physicalKeyState;

  /// Native hook state. Only meaningful once [_nativeStateKnown] is true.
  bool _nativeCapsLockDown = false;
  bool _nativeStateKnown = false;

  void start({
    required void Function() onSettingsPressed,
    required void Function() onCapsLockPressed,
  }) {
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'settingsPressed':
          onSettingsPressed();
        case 'capsLockPressed':
          _nativeCapsLockDown = true;
          _nativeStateKnown = true;
          onCapsLockPressed();
        case 'capsLockReleased':
          _nativeCapsLockDown = false;
          _nativeStateKnown = true;
      }
    });
  }

  Future<void> stop() async {
    _nativeCapsLockDown = false;
    _nativeStateKnown = false;
    _channel.setMethodCallHandler(null);
  }

  /// Whether the physical Caps Lock key is currently held down.
  ///
  /// Native hook events take precedence as soon as the first one arrives: the
  /// hook runs before Windows updates the async key state, so
  /// `GetAsyncKeyState` cannot see the event being processed.
  bool isCapsLockDown() {
    if (_nativeStateKnown) return _nativeCapsLockDown;
    return _physicalKeyState(vkCapital);
  }
}

typedef _GetAsyncKeyStateNative = Int16 Function(Int32);
typedef _GetAsyncKeyStateDart = int Function(int);

class _Win32KeyState {
  static bool _resolved = false;
  static _GetAsyncKeyStateDart? _getAsyncKeyState;

  static void _resolve() {
    if (_resolved) return;
    _resolved = true;
    if (!Platform.isWindows) return;
    try {
      final user32 = DynamicLibrary.open('user32.dll');
      _getAsyncKeyState = user32
          .lookupFunction<_GetAsyncKeyStateNative, _GetAsyncKeyStateDart>(
            'GetAsyncKeyState',
          );
    } catch (_) {
      _getAsyncKeyState = null;
    }
  }

  static bool isDown(int virtualKey) {
    _resolve();
    final fn = _getAsyncKeyState;
    if (fn == null) return false;
    return (fn(virtualKey) & 0x8000) != 0;
  }
}
