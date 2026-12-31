import 'dart:ui' show Size;

import 'package:flutter/widgets.dart';

import 'app.dart';
import 'models/companion_state.dart';
import 'window/overlay_window_service.dart';
import 'window/roam_controller.dart';

/// Companion window footprint (logical pixels), matching the runner default.
const Size kCompanionWindowSize = Size(360, 420);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Model-only overlay: transparent backdrop, and screen roaming *permitted*
  // by default. Permission is not motion: the window only starts drifting on
  // its own once the Windows session has been idle for ~30 minutes.
  final state = CompanionState.overlay();
  final windowService = OverlayWindowService();
  final roamController = RoamController();

  // Always transparent — there is no card/backdrop variant any more, so only
  // the glTF model itself is visible over the desktop.
  await windowService.configureOverlay(
    transparent: true,
    alwaysOnTop: state.alwaysOnTop,
  );
  await windowService.resetToBottomRight(kCompanionWindowSize);

  runApp(
    GeraldOverlayApp(
      state: state,
      windowService: windowService,
      roamController: roamController,
    ),
  );
}
