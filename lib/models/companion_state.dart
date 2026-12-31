import 'package:flutter/foundation.dart';

/// Application state for the Gerald desktop companion.
///
/// Pure Dart / Flutter foundation only: no window, scene or platform imports so
/// this class is trivially unit-testable.
///
/// [spinningNotifier] is the `ValueListenable<bool>` handed to
/// `CompanionViewport.spinning`; every spin mutation keeps it in sync.
///
/// [roaming] is **permission for idle-only screen roaming**: it never makes the
/// window move while the user is active at the machine. The overlay shell
/// (`GeraldCompanionShell`) starts automatic roaming only when the Windows
/// session has been idle for 30 minutes *and* this flag is on, and snaps the
/// window back to the user's home position as soon as activity resumes.
class CompanionState extends ChangeNotifier {
  CompanionState({
    bool spinning = true,
    bool roaming = false,
    bool alwaysOnTop = true,
    bool studioBackdrop = true,
  }) : _spinningNotifier = ValueNotifier<bool>(spinning),
       _spinning = spinning,
       _roaming = roaming,
       _alwaysOnTop = alwaysOnTop,
       _studioBackdrop = studioBackdrop;

  /// State used by the running overlay: the model floats over the desktop with
  /// no card/backdrop at all ([studioBackdrop] off => transparent window).
  ///
  /// [roaming] is on by default, but it only grants *permission*: the window
  /// itself stays exactly where the user put it while the session is in use
  /// and starts drifting on its own only after ~30 minutes of idle time.
  factory CompanionState.overlay({bool spinning = true}) => CompanionState(
    spinning: spinning,
    roaming: true,
    alwaysOnTop: true,
    studioBackdrop: false,
  );

  final ValueNotifier<bool> _spinningNotifier;

  bool _spinning;
  bool _roaming;
  bool _alwaysOnTop;
  bool _studioBackdrop;

  /// Number of times [studioBackdrop] changed (native transparency must be
  /// reconfigured by the shell when this increments).
  int _backdropChanges = 0;

  /// Number of times [alwaysOnTop] changed (native z-order must be reapplied
  /// by the shell when this increments).
  int _alwaysOnTopChanges = 0;

  /// Listenable consumed directly by the 3D viewport for yaw rotation.
  ValueNotifier<bool> get spinningNotifier => _spinningNotifier;

  bool get spinning => _spinning;

  /// Permission for automatic *idle* roaming (see class docs). Never causes
  /// movement while the user is active, and never overrides a drag.
  bool get roaming => _roaming;
  bool get alwaysOnTop => _alwaysOnTop;

  /// `true` renders the opaque dark-glass Studio Card; `false` renders the
  /// transparent overlay variant (desktop shows through around Gerald).
  bool get studioBackdrop => _studioBackdrop;

  int get backdropChanges => _backdropChanges;
  int get alwaysOnTopChanges => _alwaysOnTopChanges;

  void setSpinning(bool value) {
    if (_spinning == value) return;
    _spinning = value;
    _spinningNotifier.value = value;
    notifyListeners();
  }

  void toggleSpinning() => setSpinning(!_spinning);

  void setRoaming(bool value) {
    if (_roaming == value) return;
    _roaming = value;
    notifyListeners();
  }

  void toggleRoaming() => setRoaming(!_roaming);

  void setAlwaysOnTop(bool value) {
    if (_alwaysOnTop == value) return;
    _alwaysOnTop = value;
    _alwaysOnTopChanges++;
    notifyListeners();
  }

  void toggleAlwaysOnTop() => setAlwaysOnTop(!_alwaysOnTop);

  void setStudioBackdrop(bool value) {
    if (_studioBackdrop == value) return;
    _studioBackdrop = value;
    _backdropChanges++;
    notifyListeners();
  }

  void toggleStudioBackdrop() => setStudioBackdrop(!_studioBackdrop);

  @override
  void dispose() {
    _spinningNotifier.dispose();
    super.dispose();
  }
}
