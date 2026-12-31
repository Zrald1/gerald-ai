# gerald_tinyasr_bridge

Gerald Overlay's narrow `cdylib` over the **official TinyASR C API**, so local speech-to-text can
be selected in settings without an AssemblyAI call.

Upstream (`tinyasr`) builds `rlib` + `staticlib` only and its returned JSON strings are owned by
the session and die on the next call. This crate wraps it into the one DLL Dart loads with
`dart:ffi`:

- every upstream JSON string is **copied into a `CString` this bridge owns** — free only with
  `gerald_tinyasr_free_string`;
- PCM16 LE microphone audio is converted to mono f32 in `[-1, 1]` in Rust (Dart stays thin), and any
  sample rate other than **16 000 Hz** is rejected;
- every failure becomes a message in `gerald_tinyasr_last_error` and in the `err` buffer instead of a
  crash (null handles, odd byte counts, empty language, a language list, a language the model lacks);
- TinyASR's "exactly one language per recognition" rule is enforced before the engine is touched.

## Pinned upstream

| | |
|---|---|
| crate | `https://github.com/dkaraush/tinyasr` |
| rev | `c2e03f26442ab2e4b9e14c3919a85eede2f86d84` |
| features | `c-api`, `std` |
| `tinyasr_version()` | 10 (one language per recognition; TZF1–TZF7, Silero VAD v5/v6) |
| edition | 2021 (crate), `panic = "abort"`, `lto = "thin"`, `codegen-units = 1` |

The revision is pinned in `Cargo.toml`. The model packs in `assets/tinyasr/` (`en-es-it-pt` pack,
`silero_vad.onnx`, `tinylid.bin`, `tinypar.tpar`) were published for this exact rev; a different rev
needs a rebuild **and** a re-verified model manifest.

## Build

```powershell
cd tools\tinyasr_bridge
cargo build --release
```

Needs a Rust toolchain with the MSVC target (the repo's host toolchain is
`stable-x86_64-pc-windows-msvc`). First build clones the pinned `tinyasr` git dependency.

Output (Windows MSVC, the default target on this machine):

```
tools\tinyasr_bridge\target\release\gerald_tinyasr_bridge.dll
```

When the target is passed explicitly (`cargo build --release --target x86_64-pc-windows-msvc`), it
lands in `target\x86_64-pc-windows-msvc\release\gerald_tinyasr_bridge.dll` — that is the path
`windows/CMakeLists.txt` installs next to `gerald_overlay.exe` when it exists.

Recorded build (this machine, Rust 1.92.0, `--release`):

| | |
|---|---|
| bytes | 1212928 |
| sha256 | `e4dcf7e22373d668aeace3c5e1fddaa530b338d3f1b0349ae90532ee05ed63c5` |

The DLL is **not required** for the normal AssemblyAI build: `windows/CMakeLists.txt` only installs
it when present, and the app falls back to a clear error if TinyASR local is selected without it.

## ABI

All handles are opaque `*mut c_void`. `err` is a caller buffer (`*mut c_char`, `err_len` bytes,
512 is the documented size); every entry point also records the reason in the process-global
`gerald_tinyasr_last_error`. No threading is added: one session per handle, one call in flight at a
time (upstream: "not thread-safe per object"; `models` is read-only and may serve several
sessions).

| symbol | signature | notes |
|---|---|---|
| `gerald_tinyasr_abi_version` | `uint32_t (void)` | `(BRIDGE_ABI << 16) \| tinyasr_version()`. This bridge is ABI 1, so a healthy build returns `0x0001000a`. Dart asserts the low 16 bits are 10 (the API/model version) and the high 16 bits match the bridge it was written against. |
| `gerald_tinyasr_models_load` | `void* (const char* asr_path, const char* vad_path, char* err, size_t err_len)` | wraps `tinyasr_load_file`; `NULL` on failure. Loads the uncompressed `.tzf` recognizer and `silero_vad.onnx`. |
| `gerald_tinyasr_models_set_para` | `int32_t (void* models, const char* para_path, char* err, size_t err_len)` | wraps `tinyasr_set_para_file`; 1/0. Present in the ABI, **not called by v1 streaming** (`replace` is unwired). Empty path disables paragraphing. |
| `gerald_tinyasr_lang_count` | `uint32_t (const void* models)` | wraps `tinyasr_lang_count` (0 for a null handle). |
| `gerald_tinyasr_langs_json` | `int32_t (const void* models, char* out, size_t out_len)` | writes `["en","es","it","pt"]` (NUL-terminated) into `out`; returns bytes written, or `-1` with the needed size in `last_error` when `out` is too small/null. |
| `gerald_tinyasr_chunk_ms` | `uint32_t (const void* models)` | wraps `tinyasr_chunk_ms`. |
| `gerald_tinyasr_models_free` | `void (void* models)` | wraps `tinyasr_free`; free every session made from it first. |
| `gerald_tinyasr_session_new` | `void* (const void* models, const char* lang, uint32_t beam, int32_t low_cpu, char* err, size_t err_len)` | wraps `tinyasr_session_new` with `clock = NULL`. `beam` 0 = upstream default (4), 1 = greedy. `low_cpu` non-zero saves CPU. `lang` must be exactly one code; a list, an empty string or a code the model lacks is an error (`NULL` + reason). |
| `gerald_tinyasr_session_push_pcm16` | `char* (void* session, const uint8_t* pcm16_le, size_t n_bytes, uint32_t sample_rate)` | converts PCM16 LE -> f32 in Rust (thread-local scratch, no per-call allocation once warm) and returns an **owned** copy of the upstream JSON event array, or `NULL` when there is nothing to report or the call was invalid (`last_error` set; a null session is a plain `NULL`). Non-16 000 Hz, odd byte counts and a null buffer with a non-zero length are rejected. |
| `gerald_tinyasr_session_finish` | `char* (void* session)` | owned copy of the final JSON event array. `NULL` (+ `last_error`) for a null session. |
| `gerald_tinyasr_session_lang` | `char* (const void* session)` | owned copy of the session's language code, or `NULL`. |
| `gerald_tinyasr_session_free` | `void (void* session)` | wraps `tinyasr_session_free`. |
| `gerald_tinylid_load` | `void* (const char* lid_path, const char* vad_path, char* err, size_t err_len)` | reads `tinylid.bin`, `tinylid_load`, then `tinylid_set_vad(lid, silero_vad.onnx)`. `vad_path` may be empty (detection then also hears music/noise); a VAD that fails to load is a `last_error` note, not a failure. |
| `gerald_tinylid_detect_pcm16` | `int32_t (const void* lid, const uint8_t* pcm16_le, size_t n_bytes, uint32_t sample_rate, const char* candidates, char* lang_out, size_t lang_len, float* p_out)` | converts PCM16, calls `tinylid_detect`. `1` found (`lang_out` filled, `p_out` set), `0` no speech / no known candidate (`lang_out` is `""`), `-1` bad arguments (`last_error` says which). `candidates` is a comma-separated list of codes the installed pack has (e.g. `"en,es,it,pt"`). `lang_out` of 32 bytes is plenty. |
| `gerald_tinylid_free` | `void (void* lid)` | wraps `tinylid_free`. |
| `gerald_tinyasr_free_string` | `void (char* p)` | drops a string this bridge returned. **The only legal free** for `session_push_pcm16` / `session_finish` / `session_lang` results; `NULL` is a no-op. |
| `gerald_tinyasr_set_last_error` | `void (const char* msg)` | sets/clears the process-global last bridge error (null or empty clears). |
| `gerald_tinyasr_last_error` | `const char* (void)` | the last bridge-level failure, `NULL` when the last call did not fail. Valid until the next bridge call; copy immediately (Dart's `Utf8` view does). Never freed. |

Event JSON is upstream's (see `tinyasr.h`): an array of
`{"type":"commit","words":[{"text","start","end","join"?}]}`,
`{"type":"partial","open":[...],"tail":[...]}`, `{"type":"eou","at","p"}`, and
`{"type":"replace","words":[...]}` at finish when `tinypar` is loaded. `partial` replaces the
previous partial; `commit` appends; `eou` with `p > 0.5` ends the sentence. That mapping lives in
Dart (`lib/voice/tinyasr_event_mapper.dart`), not here.

## Smoke test

Two harnesses, both run against the **built DLL** (the same code path Dart takes):

```powershell
# 1. Python + ctypes: loads the DLL by path, exercises the ABI, rejects a 48 kHz push
python tools\tinyasr_bridge\smoke.py tools\tinyasr_bridge\target\release\gerald_tinyasr_bridge.dll `
    <model-dir> <audio.raw> [lang|candidates]

# 2. Rust example: LoadLibraryA + GetProcAddress on the DLL, prints every event, asserts a commit
cargo run --release --example smoke -- `
    tools\tinyasr_bridge\target\release\gerald_tinyasr_bridge.dll `
    <model-dir> <audio.raw> [lang|candidates]
```

`<model-dir>` holds the **uncompressed** `en-es-it-pt.tzf`, `silero_vad.onnx` and `tinylid.bin` — the
app's extracted `%LOCALAPPDATA%\Gerald\tinyasr\tinyasr-10-en-es-it-pt-v1\` cache, or gunzip
`assets/tinyasr/*.gz` into a scratch directory for a one-off run. `<audio.raw>` is mono 16 kHz PCM16
little-endian with no header. Pass one code (`en`) to recognize in it, or a comma-separated list
(`en,es,it,pt`) to run `tinylid` over the clip first — exactly what the Dart client does in `auto`
mode.

Generate a test clip with Windows SAPI:

```powershell
Add-Type -AssemblyName System.Speech
$s = New-Object System.Speech.Synthesis.SpeechSynthesizer
$fmt = New-Object System.Speech.AudioFormat.SpeechAudioFormatInfo(16000,
    [System.Speech.AudioFormat.AudioBitsPerSample]::Sixteen,
    [System.Speech.AudioFormat.AudioChannel]::Mono)
$s.SetOutputToWaveFile("hello.wav", $fmt)
$s.Speak("Gerald, what time is it?")
$s.Dispose()
# strip the 44-byte RIFF header (or any Python `wave` header) to get hello.raw
```

Expected: `abi version: 0x1000a`, `langs: ["en","es","it","pt"]`, live `partial` events, at least
one `commit`, an `eou`, and for the candidate list `tinylid rc=1 lang=en p=0.7…`. This was
verified on this machine with `hello_gerald.raw` (2.69 s, "Gerald, what time is it?"):
`commits=1 eous=1`, transcript `Gerald, what time is it?`.

Also verified through the DLL: `session_new` rejects `"en,es"`, `""`, and a language the model lacks
(`"ja"`); a 48 kHz push, an odd byte count, and a null buffer are rejected with a reason rather than
crashing; null handles are no-ops; `langs_json` reports the size it needs on a small buffer; a
second `session_finish` returns `[]`.

### Unit tests

```powershell
cd tools\tinyasr_bridge
cargo test --release --lib
```

7 tests: ABI version packing, one-language enforcement, PCM16 conversion (and odd-length / null
rejection), the 16 kHz-only rule, `last_error` round-trip, null-handle safety, and owned-string
free.

## Ownership rules (do not break)

1. Only `gerald_tinyasr_free_string` may free a string returned by this bridge.
2. Upstream's own `const char*` pointers are session-owned and die on the next call; the bridge
   copies them immediately, and Dart never holds one.
3. `models` outlives every session made from it; `session_free` first, then `models_free`.
4. `tinylid` handles are independent of the recognizer models and are freed with
   `gerald_tinylid_free`.
5. `gerald_tinyasr_last_error` borrows global memory: copy it before the next bridge call.
