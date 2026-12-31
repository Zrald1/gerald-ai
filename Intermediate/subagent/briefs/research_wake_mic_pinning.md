# Wake mic pinning — research digest

## The bug the user hit
During a voice call, saying "Gerald" never activates wake. Two compounding causes:
(a) `_beginWakeRetryRound` orders candidates [remembered, null(system default), ...others] — `null` follows whatever Windows currently calls the default CAPTURE endpoint, and call apps/devices flip defaults (eConsole vs eCommunications roles) or a virtual cable can BE the default.
(b) Silent-stream liveness (kDetectSilentWakeStream) only arms for explicit devices (`device != null`), so a `null` capture on a wrong/virtual endpoint is never detected.

## Windows facts (MS docs)
- Two capture roles: eConsole (multimedia default) and eCommunications (call apps). GetDefaultAudioEndpoint(eCapture, role). Call apps open eCommunications; users can set "Default Communication Device" separately in mmsys.cpl. https://learn.microsoft.com/en-us/windows/win32/coreaudio/using-the-communication-device
- Virtual/loopback endpoints enumerate as ordinary eCapture devices: "Stereo Mix"/"What U Hear" (if enabled), VB-Audio "CABLE Output", Voicemeeter "Virtual Output", OBS "Virtual Audio". They carry audio that is NOT the physical mic.
- Chromium/WebRTC never trust the null default: they enumerate endpoints and put explicit default+communications IDs first (audio_device/win/core_audio_utility_win.cc, core_audio_util_win.cc). Explicit endpoint id pinning is the industry pattern.
- WASAPI shared-mode capture is normally shareable between apps; a call app can only starve Gerald if it opens the mic EXCLUSIVE (rare). More often the endpoint picked is just wrong, not busy.

## Design direction for the fix
- Keep the retry-ladder structure; reorder candidate plan to: remembered mic -> explicit physical-looking mics (label classification) -> null LAST (still follows default flips as a last resort, keeps the original rationale as fallback).
- Classify endpoint labels: virtual/loopback heuristics ("stereo mix", "what u hear", "loopback", "cable output", "virtual", "voicemeeter", "wave", "mixage", "stereomix" case-insensitive) are NEVER tried before real mics; a remembered id wins regardless of label (user-trained truth). Pure function + unit tests.
- A captured stream on a VIRTUAL endpoint is worse than none; but if ONLY virtual endpoints exist, `null` remains the last-resort candidate (documented behavior).
- Arm silent-stream liveness for the null candidate too? Decide: a flipped default producing silence SHOULD be caught — safe to arm for null as well if the existing kDetectSilentWakeStream path supports device==null (check _armLiveness); if it requires an explicit id, skip (out of scope), the reordering is the fix.
- STT dictation path (`microphone.startPcm16Stream()` with no device, controller ~:828) has the same hazard but different UX (user actively triggers); fix ONLY if trivial (pass the remembered device). Otherwise note as follow-up.

## Sources
- https://learn.microsoft.com/en-us/windows/win32/coreaudio/using-the-communication-device
- https://learn.microsoft.com/en-us/windows/win32/coreaudio/device-roles-in-windows-vista
- https://chromium.googlesource.com/external/webrtc/+/HEAD/modules/audio_device/win/core_audio_utility_win.cc
- https://chromium.googlesource.com/chromium/src/media/+/refs/heads/main/audio/win/core_audio_util_win.cc
