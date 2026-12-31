#include "flutter_window.h"

// Canonical WASAPI include order (see the Microsoft endpoint-volume sample):
//  * `initguid.h` FIRST so the property-key GUIDs and the Core Audio IIDs are
//    *defined* in this translation unit instead of left as extern symbols that
//    would need a lib we do not link;
//  * `propkeydef.h` BEFORE `functiondiscoverykeys_devpkey.h`: the latter is
//    written in terms of the `DEFINE_PROPERTYKEY` macro, and without it the
//    header's own declarations collapse into "undeclared identifier" /
//    "redefinition" errors from inside the SDK header.
#include <initguid.h>

#include <mmdeviceapi.h>
#include <endpointvolume.h>
#include <propkeydef.h>
#include <functiondiscoverykeys_devpkey.h>
#include <propidl.h>
#include <propsys.h>
#include <windowsx.h>

#include <flutter_windows.h>

#include <cmath>
#include <memory>
#include <optional>
#include <string>
#include <variant>

#include "flutter/generated_plugin_registrant.h"
#include "utils.h"

namespace {

// Caps Lock is handled with a low-level keyboard hook instead of
// RegisterHotKey: a registered VK_CAPITAL hotkey still toggles the Caps Lock
// state, which made the long-press voice trigger leave Caps Lock enabled.
//
// The hook swallows every physical Caps Lock event so Windows never toggles on
// the physical press, and replays a single synthetic toggle when (and only
// when) the key was held for less than kCapsLockHoldThresholdMs.

// Unique dwExtraInfo tag stamped on the synthetic Caps Lock events we inject.
// Tagged (and any other injected) events pass straight through the hook so the
// replayed toggle can never re-enter Gerald's voice trigger.
constexpr ULONG_PTR kSyntheticCapsLockTag = 0x47657261;  // 'Gera'

// Must stay aligned with the 500 ms hold timer in lib/app.dart: a physical
// press shorter than this is a plain Caps Lock toggle, a longer press is the
// hold-to-talk gesture and must leave the user's Caps Lock state untouched.
constexpr ULONGLONG kCapsLockHoldThresholdMs = 500;

// App-private message used to replay the toggle outside the hook callback.
constexpr UINT kCapsLockToggleMessage = WM_APP + 0x47;

HHOOK g_caps_lock_hook = nullptr;

// The top-level window the hook reports to; set in FlutterWindow::OnCreate and
// cleared in FlutterWindow::OnDestroy.
HWND g_main_window = nullptr;

// Raw pointer to the window's method channel; valid only between
// FlutterWindow::OnCreate and FlutterWindow::OnDestroy.
flutter::MethodChannel<flutter::EncodableValue>* g_hotkey_channel = nullptr;

bool g_caps_lock_down = false;
ULONGLONG g_caps_lock_down_ms = 0;

void NotifyDart(const char* method) {
  if (g_hotkey_channel == nullptr) {
    return;
  }
  g_hotkey_channel->InvokeMethod(
      method, std::make_unique<flutter::EncodableValue>());
}

// Replays one normal Caps Lock toggle, tagged so the hook lets it through.
void SendSyntheticCapsLockToggle() {
  INPUT inputs[2] = {};
  const UINT scan_code = MapVirtualKey(VK_CAPITAL, MAPVK_VK_TO_VSC);

  inputs[0].type = INPUT_KEYBOARD;
  inputs[0].ki.wVk = VK_CAPITAL;
  inputs[0].ki.wScan = static_cast<WORD>(scan_code);
  inputs[0].ki.dwExtraInfo = kSyntheticCapsLockTag;

  inputs[1].type = INPUT_KEYBOARD;
  inputs[1].ki.wVk = VK_CAPITAL;
  inputs[1].ki.wScan = static_cast<WORD>(scan_code);
  inputs[1].ki.dwFlags = KEYEVENTF_KEYUP;
  inputs[1].ki.dwExtraInfo = kSyntheticCapsLockTag;

  SendInput(2, inputs, sizeof(INPUT));
}

// Replays the deferred toggle from a message-loop turn instead of from inside
// the hook callback: a hook proc that injects input can time out
// (LowLevelHooksTimeout), which makes Windows silently unhook us.
void QueueSyntheticCapsLockToggle() {
  if (g_main_window == nullptr ||
      !PostMessageW(g_main_window, kCapsLockToggleMessage, 0, 0)) {
    SendSyntheticCapsLockToggle();
  }
}

LRESULT CALLBACK CapsLockKeyboardProc(int code, WPARAM wparam, LPARAM lparam) {
  if (code == HC_ACTION && lparam != 0) {
    const KBDLLHOOKSTRUCT* event =
        reinterpret_cast<const KBDLLHOOKSTRUCT*>(lparam);
    if (event->vkCode == VK_CAPITAL) {
      const bool synthetic =
          (event->flags & LLKHF_INJECTED) != 0 ||
          event->dwExtraInfo == kSyntheticCapsLockTag;
      if (synthetic) {
        // Our own replay (or any other injected input): let Windows handle it
        // and never notify Dart, so restoration cannot recurse.
        return CallNextHookEx(g_caps_lock_hook, code, wparam, lparam);
      }

      const bool is_key_up = (wparam == WM_KEYUP || wparam == WM_SYSKEYUP);
      if (is_key_up) {
        // Only close a hold we actually opened; a stray up is still swallowed
        // so Windows never toggles from the physical release.
        if (g_caps_lock_down) {
          const ULONGLONG held_ms = GetTickCount64() - g_caps_lock_down_ms;
          g_caps_lock_down = false;
          g_caps_lock_down_ms = 0;
          NotifyDart("capsLockReleased");
          // Short press: replay the toggle Windows never saw. Long press: the
          // hold-to-talk gesture is complete and the user's Caps Lock state is
          // deliberately left exactly as it was.
          if (held_ms < kCapsLockHoldThresholdMs) {
            QueueSyntheticCapsLockToggle();
          }
        }
        return 1;
      }

      // Key down (auto-repeat included).
      if (!g_caps_lock_down) {
        g_caps_lock_down = true;
        g_caps_lock_down_ms = GetTickCount64();
        NotifyDart("capsLockPressed");
      }
      return 1;
    }
  }
  return CallNextHookEx(g_caps_lock_hook, code, wparam, lparam);
}

}  // namespace

namespace {

// --- Capture-volume guard ---------------------------------------------------
//
// The wake word dies when the default capture endpoint's Windows volume scalar
// sits near 0.30 (peak amplitude ~0.04, under the room noise floor), and an
// external app keeps resetting that scalar. Dart therefore re-asserts the guard
// on every wake-listener start; the native side just does one cheap
// check-and-raise per call.
//
// IAudioEndpointVolume is the correct surface for a capture endpoint: hardware
// control when the device exposes one, software gain otherwise. `eCapture`
// selects microphones (never `eRender`, which is speakers).

constexpr double kDefaultVolumeFloor = 0.70;
constexpr double kDefaultVolumeTarget = 0.80;

// Owns COM only when this call actually initialized it. The Flutter Windows
// runner thread is already an STA, which surfaces as S_FALSE from
// CoInitializeEx: in that case the apartment belongs to the process, so
// CoUninitialize must NOT be called (it would tear down the runner's COM).
class ComScope {
 public:
  ComScope() {
    const HRESULT hr = ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    owns_ = (hr == S_OK);
  }
  ~ComScope() {
    if (owns_) ::CoUninitialize();
  }
  ComScope(const ComScope&) = delete;
  ComScope& operator=(const ComScope&) = delete;

 private:
  bool owns_ = false;
};

template <typename T>
void SafeRelease(T** pointer) {
  if (pointer != nullptr && *pointer != nullptr) {
    (*pointer)->Release();
    *pointer = nullptr;
  }
}

// UTF-8 friendly name of an endpoint ("Microphone (UGREEN Camera Audio)"),
// diagnostics only: any failure simply yields an empty string.
std::string DeviceFriendlyName(IMMDevice* device) {
  if (device == nullptr) return std::string();
  IPropertyStore* store = nullptr;
  if (FAILED(device->OpenPropertyStore(STGM_READ, &store)) ||
      store == nullptr) {
    return std::string();
  }
  std::string name;
  PROPVARIANT value;
  ::PropVariantInit(&value);
  if (SUCCEEDED(store->GetValue(PKEY_Device_FriendlyName, &value)) &&
      value.vt == VT_LPWSTR && value.pwszVal != nullptr) {
    name = Utf8FromUtf16(value.pwszVal);
  }
  ::PropVariantClear(&value);
  store->Release();
  return name;
}

std::optional<double> ReadDoubleArg(const flutter::EncodableMap& map,
                                    const char* key) {
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return std::nullopt;
  const flutter::EncodableValue& value = it->second;
  if (std::holds_alternative<double>(value)) {
    return std::get<double>(value);
  }
  if (std::holds_alternative<int32_t>(value)) {
    return static_cast<double>(std::get<int32_t>(value));
  }
  if (std::holds_alternative<int64_t>(value)) {
    return static_cast<double>(std::get<int64_t>(value));
  }
  return std::nullopt;
}

// A scalar outside (0, 1] is a bug on the caller side: fall back to the
// documented default instead of writing garbage into the endpoint.
double SanitizeScalar(const std::optional<double>& value, double fallback) {
  if (!value.has_value()) return fallback;
  const double raw = *value;
  if (std::isnan(raw)) return fallback;
  if (raw <= 0.0 || raw > 1.0) return fallback;
  return raw;
}

// Never throws and never returns an error code to Dart: every outcome is a
// structured reply map, so a missing endpoint can never break the caller.
flutter::EncodableMap EnsureCaptureVolume(double floor, double target) {
  const double safe_floor = SanitizeScalar(floor, kDefaultVolumeFloor);
  const double safe_target = SanitizeScalar(target, kDefaultVolumeTarget);

  ComScope com;

  IMMDeviceEnumerator* enumerator = nullptr;
  IMMDevice* device = nullptr;
  IAudioEndpointVolume* volume = nullptr;

  std::string device_name;
  std::string error;
  bool muted_before = false;
  double scalar_before = 0.0;
  double scalar_after = 0.0;
  bool changed = false;
  bool ok = false;

  do {
    HRESULT hr = ::CoCreateInstance(
        __uuidof(MMDeviceEnumerator), nullptr, CLSCTX_INPROC_SERVER,
        __uuidof(IMMDeviceEnumerator),
        reinterpret_cast<void**>(&enumerator));
    if (FAILED(hr) || enumerator == nullptr) {
      error = "enumerator_failed";
      break;
    }

    // eCapture = microphones; eConsole = the user's default role (the same
    // endpoint the wake listener's shared-mode stream opens).
    hr = enumerator->GetDefaultAudioEndpoint(eCapture, eConsole, &device);
    if (FAILED(hr) || device == nullptr) {
      error = "no_default_endpoint";
      break;
    }

    device_name = DeviceFriendlyName(device);

    hr = device->Activate(__uuidof(IAudioEndpointVolume),
                          CLSCTX_INPROC_SERVER, nullptr,
                          reinterpret_cast<void**>(&volume));
    if (FAILED(hr) || volume == nullptr) {
      error = "activate_failed";
      break;
    }

    BOOL muted = FALSE;
    hr = volume->GetMute(&muted);
    if (FAILED(hr)) {
      error = "read_mute_failed";
      break;
    }
    muted_before = (muted != FALSE);

    float scalar = 0.0f;
    hr = volume->GetMasterVolumeLevelScalar(&scalar);
    if (FAILED(hr)) {
      error = "read_scalar_failed";
      break;
    }
    scalar_before = static_cast<double>(scalar);
    scalar_after = scalar_before;

    if (muted_before) {
      hr = volume->SetMute(FALSE, nullptr);
      if (FAILED(hr)) {
        error = "set_mute_failed";
        break;
      }
      changed = true;
    }

    if (scalar_before < safe_floor) {
      hr = volume->SetMasterVolumeLevelScalar(
          static_cast<float>(safe_target), nullptr);
      if (FAILED(hr)) {
        error = "set_scalar_failed";
        break;
      }
      changed = true;
    }

    // Report what the endpoint actually holds now, not what we asked for.
    float after = 0.0f;
    if (SUCCEEDED(volume->GetMasterVolumeLevelScalar(&after))) {
      scalar_after = static_cast<double>(after);
    }
    ok = true;
  } while (false);

  SafeRelease(&volume);
  SafeRelease(&device);
  SafeRelease(&enumerator);

  flutter::EncodableMap reply;
  reply[flutter::EncodableValue("ok")] = flutter::EncodableValue(ok);
  reply[flutter::EncodableValue("device")] = flutter::EncodableValue(device_name);
  reply[flutter::EncodableValue("muted_before")] =
      flutter::EncodableValue(muted_before);
  reply[flutter::EncodableValue("scalar_before")] =
      flutter::EncodableValue(scalar_before);
  reply[flutter::EncodableValue("scalar_after")] =
      flutter::EncodableValue(scalar_after);
  reply[flutter::EncodableValue("changed")] = flutter::EncodableValue(changed);
  reply[flutter::EncodableValue("error")] = flutter::EncodableValue(error);
  return reply;
}

void HandleCaptureVolumeCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (call.method_name() != "ensure_capture_volume") {
    result->NotImplemented();
    return;
  }
  double floor = kDefaultVolumeFloor;
  double target = kDefaultVolumeTarget;
  const flutter::EncodableValue* arguments = call.arguments();
  if (arguments != nullptr &&
      std::holds_alternative<flutter::EncodableMap>(*arguments)) {
    const auto& map = std::get<flutter::EncodableMap>(*arguments);
    floor = SanitizeScalar(ReadDoubleArg(map, "floor"), kDefaultVolumeFloor);
    target = SanitizeScalar(ReadDoubleArg(map, "target"), kDefaultVolumeTarget);
  }
  result->Success(flutter::EncodableValue(EnsureCaptureVolume(floor, target)));
}

}  // namespace

namespace {

// --- Per-pixel click-through hit mask ---------------------------------------
//
// The overlay is ONE rectangular HWND, so without help every transparent
// viewport pixel still eats the click. Dart therefore pushes an analytic hit
// mask — the rectangles of the interactive widgets plus circles for the
// rendered model's silhouette, all in *logical* viewport coordinates — and
// `WM_NCHITTEST` answers HTTRANSPARENT outside them, which makes Windows pass
// the click to whatever window is underneath.
//
// Design points:
//  * PUSH, not pull: the mask is replaced when it changes, and the hit test is
//    a few float comparisons, because `WM_NCHITTEST` fires on every mouse move.
//  * The rects/circles are stored premultiplied by the logical->physical scale
//    captured when the mask arrived, so the hot path does not call
//    `GetDpiForWindow` per mouse move.
//  * Disabled (the default, and what presenter mode sets) means HTCLIENT
//    everywhere: exactly the pre-feature behavior.
struct HitMask {
  bool enabled = false;
  double logical_width = 0.0;
  double logical_height = 0.0;
  // [left, top, right, bottom] * scale, physical client pixels.
  std::vector<double> rects;
  // [cx, cy, radius] * scale, physical client pixels.
  std::vector<double> circles;

  // Device-pixel-ratio the shapes were scaled with; refreshed whenever the
  // mask changes or the window crosses a monitor boundary.
  double scale = 1.0;
  double raw_width = 0.0;
  double raw_height = 0.0;
  std::vector<double> raw_rects;
  std::vector<double> raw_circles;

  bool Contains(double x, double y) const {
    for (size_t i = 0; i + 3 < rects.size(); i += 4) {
      if (x >= rects[i] && x < rects[i + 2] && y >= rects[i + 1] &&
          y < rects[i + 3]) {
        return true;
      }
    }
    for (size_t i = 0; i + 2 < circles.size(); i += 3) {
      const double dx = x - circles[i];
      const double dy = y - circles[i + 1];
      const double r = circles[i + 2];
      if (dx * dx + dy * dy <= r * r) return true;
    }
    return false;
  }

  // Re-applies |scale| to the stored logical shapes.
  void Rescale(double new_scale) {
    scale = new_scale;
    rects.resize(raw_rects.size());
    for (size_t i = 0; i < raw_rects.size(); ++i) {
      rects[i] = raw_rects[i] * scale;
    }
    circles.resize(raw_circles.size());
    for (size_t i = 0; i < raw_circles.size(); ++i) {
      circles[i] = raw_circles[i] * scale;
    }
  }

};

HitMask g_hit_mask;

std::vector<double> ReadDoubleList(const flutter::EncodableMap& map,
                                   const char* key) {
  std::vector<double> out;
  const auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return out;
  const flutter::EncodableValue& value = it->second;
  if (!std::holds_alternative<flutter::EncodableList>(value)) return out;
  const auto& list = std::get<flutter::EncodableList>(value);
  out.reserve(list.size());
  for (const auto& item : list) {
    if (std::holds_alternative<double>(item)) {
      out.push_back(std::get<double>(item));
    } else if (std::holds_alternative<int32_t>(item)) {
      out.push_back(static_cast<double>(std::get<int32_t>(item)));
    } else if (std::holds_alternative<int64_t>(item)) {
      out.push_back(static_cast<double>(std::get<int64_t>(item)));
    } else {
      out.push_back(0.0);
    }
  }
  return out;
}

void UpdateHitMask(HWND hwnd, const flutter::EncodableMap& map) {
  const auto enabled_it = map.find(flutter::EncodableValue("enabled"));
  const bool enabled = enabled_it != map.end() &&
                       std::holds_alternative<bool>(enabled_it->second) &&
                       std::get<bool>(enabled_it->second);
  const auto width = ReadDoubleArg(map, "w");
  const auto height = ReadDoubleArg(map, "h");

  g_hit_mask.raw_rects = ReadDoubleList(map, "r");
  g_hit_mask.raw_circles = ReadDoubleList(map, "c");
  g_hit_mask.raw_width = width.value_or(0.0);
  g_hit_mask.raw_height = height.value_or(0.0);
  g_hit_mask.enabled =
      enabled && g_hit_mask.raw_width > 0.0 && g_hit_mask.raw_height > 0.0;
  g_hit_mask.logical_width = g_hit_mask.raw_width;
  g_hit_mask.logical_height = g_hit_mask.raw_height;

  UINT dpi = 96;
  if (hwnd != nullptr) {
    dpi = FlutterDesktopGetDpiForHWND(hwnd);
  }
  g_hit_mask.Rescale(dpi / 96.0);
}

// Decides whether the client point |x|,|y| (physical pixels) belongs to the
// window or should fall through. Trivially cheap: shape loops over a handful of
// entries, no syscalls, no allocation.
bool PointFallsThrough(double x, double y) {
  if (!g_hit_mask.enabled) return false;
  return !g_hit_mask.Contains(x, y);
}

void HandleHitMaskCall(
    HWND hwnd,
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (call.method_name() != "set_hit_mask") {
    result->NotImplemented();
    return;
  }
  const flutter::EncodableValue* arguments = call.arguments();
  if (arguments != nullptr &&
      std::holds_alternative<flutter::EncodableMap>(*arguments)) {
    UpdateHitMask(hwnd, std::get<flutter::EncodableMap>(*arguments));
  } else {
    g_hit_mask.enabled = false;
  }
  result->Success(flutter::EncodableValue());
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());

  hotkey_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "gerald/global_hotkeys",
          &flutter::StandardMethodCodec::GetInstance());

  // Best-effort capture-volume guard (see EnsureCaptureVolume above). Its own
  // channel so the hotkey channel keeps its one-way notification role.
  capture_volume_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "gerald/capture_volume",
          &flutter::StandardMethodCodec::GetInstance());
  capture_volume_channel_->SetMethodCallHandler(HandleCaptureVolumeCall);

  // Per-pixel click-through mask (see g_hit_mask above). Its own channel so the
  // hot path never shares a handler with the volume guard.
  hit_mask_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "gerald/viewport_hit_mask",
          &flutter::StandardMethodCodec::GetInstance());
  HWND mask_hwnd = GetHandle();
  hit_mask_channel_->SetMethodCallHandler(
      [mask_hwnd](
          const flutter::MethodCall<flutter::EncodableValue>& call,
          std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
              result) { HandleHitMaskCall(mask_hwnd, call, std::move(result)); });

  // System-wide shortcuts requested by the desktop companion. Ctrl+1 opens the
  // hidden settings panel and is registered directly because the
  // cross-platform hotkey packages do not support it reliably on Windows.
  //
  // Caps Lock is deliberately NOT registered here: RegisterHotKey delivers the
  // key to the system too, so Windows still toggles Caps Lock. It is observed
  // through the low-level keyboard hook below instead.
  RegisterHotKey(GetHandle(), kSettingsHotkeyId, MOD_CONTROL | MOD_NOREPEAT,
                 0x31);  // '1'

  g_main_window = GetHandle();
  g_hotkey_channel = hotkey_channel_.get();
  g_caps_lock_down = false;
  g_caps_lock_down_ms = 0;
  // A failed install simply leaves the hook null: nothing is swallowed, Caps
  // Lock keeps behaving normally and the voice trigger is unavailable.
  g_caps_lock_hook = SetWindowsHookEx(WH_KEYBOARD_LL, CapsLockKeyboardProc,
                                      GetModuleHandle(nullptr), 0);

  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  g_hotkey_channel = nullptr;
  g_caps_lock_down = false;
  g_caps_lock_down_ms = 0;
  if (g_caps_lock_hook != nullptr) {
    UnhookWindowsHookEx(g_caps_lock_hook);
    g_caps_lock_hook = nullptr;
  }
  g_main_window = nullptr;
  if (GetHandle()) {
    UnregisterHotKey(GetHandle(), kSettingsHotkeyId);
  }
  hotkey_channel_ = nullptr;
  // The handler is owned by the messenger, so detach it before the channel dies.
  if (capture_volume_channel_) {
    capture_volume_channel_->SetMethodCallHandler(nullptr);
    capture_volume_channel_ = nullptr;
  }
  // The hit mask is stale the moment the window goes away: clear it so a fresh
  // window starts fully clickable instead of inheriting the old shapes.
  g_hit_mask = HitMask();
  if (hit_mask_channel_) {
    hit_mask_channel_->SetMethodCallHandler(nullptr);
    hit_mask_channel_ = nullptr;
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_NCHITTEST: {
      // Per-pixel click-through. Screen coordinates come in the lparam (already
      // signed: the high word is negative for monitors left of / above the
      // primary one, hence GET_X/Y_LPARAM rather than a raw cast).
      const int screen_x = GET_X_LPARAM(lparam);
      const int screen_y = GET_Y_LPARAM(lparam);
      POINT point = {screen_x, screen_y};
      // ScreenToClient keeps working for any monitor layout, including
      // negative desktop origins.
      if (::ScreenToClient(hwnd, &point) && g_hit_mask.enabled) {
        // A drag that started on an opaque pixel must keep working while the
        // cursor crosses transparent zones: once the button is down the window
        // has captured the mouse and Windows no longer routes hit testing, but
        // we also refuse to report through while a button is held so a
        // re-hit-test during the drag can never cancel it.
        const bool button_down =
            (::GetKeyState(VK_LBUTTON) & 0x8000) != 0 ||
            (::GetKeyState(VK_RBUTTON) & 0x8000) != 0 ||
            (::GetKeyState(VK_MBUTTON) & 0x8000) != 0;
        if (!button_down &&
            PointFallsThrough(static_cast<double>(point.x),
                              static_cast<double>(point.y))) {
          return HTTRANSPARENT;
        }
      }
      // Everything else (interactive regions, the model footprint, and any
      // non-client hit) falls through to the default processing below, so
      // clicks on them behave exactly as before. Presenter-mode click-through
      // is whole-window (`setIgnoreMouseEvents`) and does not use this path.
      break;
    }
    case kCapsLockToggleMessage:
      SendSyntheticCapsLockToggle();
      return 0;
    case WM_HOTKEY:
      if (hotkey_channel_ && wparam == kSettingsHotkeyId) {
        hotkey_channel_->InvokeMethod(
            "settingsPressed", std::make_unique<flutter::EncodableValue>());
      }
      return 0;
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
