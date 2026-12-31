#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <vector>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Channel used to forward global hotkey events into Dart.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> hotkey_channel_;

  // Channel hosting `ensure_capture_volume`: the Dart side asks the runner to
  // un-mute / raise the default capture endpoint so the wake word keeps
  // working when the Windows mic scalar is reset behind the app's back.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      capture_volume_channel_;

  // Per-pixel click-through: Dart pushes a compact hit mask (interactive
  // widget rects + the rendered model's footprint circles) on this channel and
  // the `WM_NCHITTEST` handler answers from it, so transparent viewport
  // pixels let clicks fall through to the window behind. The lookup is local
  // and allocation-free: hit testing runs on every mouse move.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      hit_mask_channel_;

  // (Hit-mask state itself lives in an anonymous-namespace singleton in
  // flutter_window.cpp, like the capture-volume/hotkey globals, so the
  // WM_NCHITTEST hot path touches no object through a pointer.)

  static constexpr int kSettingsHotkeyId = 1;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
