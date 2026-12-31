# Bundled offline speech-to-text (TinyASR) assets

These files back Gerald's optional **local** speech-to-text provider
(`sttProvider = tinyasr_local`). They are loaded by the prebuilt Rust bridge
`gerald_tinyasr_bridge.dll` (built from `tools/tinyasr_bridge/`, a thin wrapper
around the upstream TinyASR `c-api`) through `lib/voice/tinyasr_stt_client.dart`.
When this provider is selected no microphone audio leaves the machine. The
default provider is still AssemblyAI cloud STT; nothing here is loaded unless
the user switches to TinyASR.

The `.gz` files in this directory are the **app bundle payload** (so the app
bundle grows ~38 MiB instead of ~70 MiB). `manifest.json` records for every
file the gz size + gz sha256 and, more importantly, the exact uncompressed byte
size + sha256 that the runtime cache verification checks after gunzip.

## Model source

* Runtime repository: <https://github.com/dkaraush/tinyasr>
  pinned at commit `c2e03f26442ab2e4b9e14c3919a85eede2f86d84`
* Model hub: <https://huggingface.co/TelegramMessenger/TinyASR>
* License: Apache-2.0 (`LICENSE` in this directory is the verbatim upstream
  license file). See `NOTICE` for the Silero VAD (MIT) and YODAS v3 (CC BY 3.0,
  training corpus) attributions.
* Upstream runtime version: `tinyasrVersion: 10` (also recorded in
  `manifest.json`; the C API reports the same value via
  `tinyasr_version()`).
* Bundled model pack: `en-es-it-pt` — English + Spanish + Italian + Portuguese,
  INT4 quantized Zapformer/Zipformer pack, 16 kHz mono input.

Do **not** swap these for sherpa-onnx TinyASR conversions or unofficial ONNX
exports (`istupakov/tinyasr-onnx`, `efwfe/TinyASR-ONNX`): the official packs are
Apache-2.0 and match the official runtime's event JSON.

## Files in this directory

| File | gz bytes | Raw file | Raw bytes | Purpose |
| --- | ---: | --- | ---: | --- |
| `en-es-it-pt.tzf.gz` | 32,201,841 | `en-es-it-pt.tzf` | 36,923,569 | INT4 model pack (en/es/it/pt) |
| `silero_vad.onnx.gz` | 1,936,861 | `silero_vad.onnx` | 2,204,103 | built-in Silero VAD used by TinyASR |
| `tinylid.bin.gz` | 3,878,012 | `tinylid.bin` | 4,443,098 | `tinylid` spoken language ID (auto language mode) |
| `tinypar.tpar.gz` | 714,848 | `tinypar.tpar` | 809,036 | `tinypar` paragraphing model |

Non-binary files:

| File | Purpose |
| --- | --- |
| `manifest.json` | `gerald.tinyasr.assets.v1` — per-file gz/raw sizes + sha256, `tinyasrVersion`, `modelPack`, `languages` |
| `LICENSE` | verbatim upstream Apache-2.0 text |
| `NOTICE` | TinyASR / Silero VAD / YODAS v3 attribution and source URLs |

`manifest.json` top-level keys used by the runtime installer: `format`
(`gerald.tinyasr.assets.v1`), `upstream.repo` / `upstream.commit`,
`tinyasrVersion` (10), `modelPack` (`en-es-it-pt`), `languages`, `cacheDir` /
`assetVersion` (`tinyasr-10-en-es-it-pt-v1`), and `entries`. Each entry carries
`name` (uncompressed file name, aliased as `file`), `gzName` (bundled asset
file name), `kind` (`model-pack` / `vad` / `lid` / `par`), `required`,
`gzBytes`, `rawBytes`, `rawSha256` (aliased as `sha256`) and `gzSha256` — where
`rawSha256`/`rawBytes` always describe the **uncompressed** file (the cache
verification authority) and `gzSha256`/`gzBytes` the bundled `.gz`.

The raw sha256 values (authoritative for cache verification, also in
`manifest.json`):

```
en-es-it-pt.tzf  93d31b5893148bc52012611ad0075fd84d1b51eee5b32bac8fca39fa1c8afdf3
silero_vad.onnx  f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31
tinylid.bin      fd4535843d26625a3267b5ca269e145007c62188da718672930bb409653e64bc
tinypar.tpar     0a1d94dd4580a67ba3a38946ff66681e2640bf02e411604410a12b6103896ac9
```

Not bundled: the `ja` pack (`ja.tzf.gz`, ~37 MiB gz), the other TinyASR
language packs, upstream sample audio, the TinyASR Rust runtime source, and the
built `gerald_tinyasr_bridge.dll` (CMake install step, not a Flutter asset).

## Uncompressed cache location

At runtime `lib/voice/tinyasr_model_store.dart` decompresses the bundled `.gz`
entries into a versioned, per-model-pack directory so stale copies are replaced
when the manifest changes:

```
%LOCALAPPDATA%\Gerald\tinyasr\<cacheDir>\
    en-es-it-pt.tzf
    silero_vad.onnx
    tinylid.bin
    tinypar.tpar
```

`<cacheDir>` is `tinyasr-10-en-es-it-pt-v1` (see `cacheDir` / `assetVersion`
in `manifest.json`): `tinyasr-<tinyasrVersion>-<modelPack>-v1`. Each file is
written to a temp name, verified against `rawBytes` + `rawSha256`, then renamed
into place, so a partially written cache entry is never used.

Development / testing overrides (no bundling required):

* `GERALD_TINYASR_MODEL_DIR` — point directly at an already-uncompressed
  directory containing the four raw files; skips gunzip and verification.
* `GERALD_TINYASR_DLL` — override the path of `gerald_tinyasr_bridge.dll`
  (default: next to `gerald_overlay.exe`).

## Adding the Japanese pack (`ja.tzf.gz`) later

1. Download the official `ja` pack from the TinyASR model hub
   (<https://huggingface.co/TelegramMessenger/TinyASR>) and gzip it to
   `assets/tinyasr/ja.tzf.gz` (single-member gzip, e.g. `gzip -9 -k -n ja.tzf`).
2. Add an entry to `manifest.json` — `name: "ja.tzf"`, `gzName: "ja.tzf.gz"`,
   `kind: "model-pack"`, `language: "ja"`, `languages: ["ja"]`, then fill in
   `gzBytes`, `rawBytes`, `rawSha256`, `gzSha256` with the command below.
3. Add `"ja"` to the top-level `languages` array.
4. Add `assets/tinyasr/ja.tzf.gz` to the `flutter: assets:` list in
   `pubspec.yaml` (explicit per-file entry — never add the directory).
5. Bump `<cacheDir>` (e.g. `tinyasr-10-en-es-it-pt-v1` → a new version) **only**
   if existing unpacked files change contents; adding an extra pack is
   additive, but the Dart installer keys its cache directory off `cacheDir`, so
   bump it whenever any entry's raw hash changes.
6. Make sure the `ja` language is offered by the settings language selector
   (`tinyAsrLanguage`), and that auto-LID candidates include it.

A separate pack is a separate `.tzf`: a session is created for exactly one
language code, so `ja` cannot be served by the bundled `en-es-it-pt` pack.

## How the hashes were generated

All values in `manifest.json` were computed from the files actually committed
in this directory (never copied from a model card). With Python 3.9+ (stdlib
only; a Blender-batch Python session also works in this repo):

```python
import gzip, hashlib, json, os

d = "assets/tinyasr"
out = {}
for name in sorted(os.listdir(d)):
    if not name.endswith(".gz"):
        continue
    path = os.path.join(d, name)
    gz = open(path, "rb").read()
    raw = gzip.decompress(gz)
    out[name] = {
        "gzBytes": len(gz),
        "gzSha256": hashlib.sha256(gz).hexdigest(),
        "rawBytes": len(raw),
        "rawSha256": hashlib.sha256(raw).hexdigest(),
    }
print(json.dumps(out, indent=2))
```

PowerShell equivalent (raw side; `gzSha256` via `Get-FileHash`):

```powershell
$py = @'
import gzip, hashlib, sys
raw = gzip.decompress(open(sys.argv[1], "rb").read())
print(len(raw), hashlib.sha256(raw).hexdigest())
'@
foreach ($f in Get-ChildItem assets/tinyasr/*.gz) {
  $out = $py | python - $f.FullName
  "{0} gzBytes={1} raw={2}" -f $f.Name, $f.Length, $out
}
```

Verification (run after editing `manifest.json`, and in CI-style checks):

```python
import gzip, hashlib, json, os

m = json.load(open("assets/tinyasr/manifest.json", encoding="utf-8"))
assert m["format"] == "gerald.tinyasr.assets.v1"
for e in m["entries"]:
    gz = open(os.path.join("assets/tinyasr", e["gzName"]), "rb").read()
    raw = gzip.decompress(gz)
    assert len(gz) == e["gzBytes"], (e["gzName"], len(gz))
    assert hashlib.sha256(gz).hexdigest() == e["gzSha256"], e["gzName"]
    assert len(raw) == e["rawBytes"], (e["name"], len(raw))
    assert hashlib.sha256(raw).hexdigest() == e["rawSha256"], e["name"]
    print("ok", e["gzName"], len(gz), "->", len(raw))
```

## re-downloading / refreshing a pack

1. Fetch the pack from the TinyASR model hub at the pinned upstream commit.
2. Re-gzip it and re-run the hash snippet above; update `manifest.json`
   (`gzBytes`, `gzSha256`, `rawBytes`, `rawSha256`) and the table in this
   README.
3. Bump `cacheDir` (and `tinyasrVersion` if the runtime version moved) so
   existing users' caches are rebuilt instead of silently reused.
4. Keep `pubspec.yaml` asset entries explicit and unchanged in ordering.
