# Bundled offline wake-word (keyword spotting) assets

These files back Gerald's offline **"Gerald" / "hey Gerald"** wake word. They are
loaded by the `sherpa_onnx` Flutter package (`KeywordSpotter`) in
`lib/voice/wake_word_service.dart`; no wake audio ever leaves the machine — the
microphone stream is decoded locally by the ONNX models below.

## Model source

* Release: <https://github.com/k2-fsa/sherpa-onnx/releases/tag/kws-models>
* Archive: `sherpa-onnx-kws-zipformer-gigaspeech-3.3M-2024-01-01.tar.bz2`
  (<https://github.com/k2-fsa/sherpa-onnx/releases/download/kws-models/sherpa-onnx-kws-zipformer-gigaspeech-3.3M-2024-01-01.tar.bz2>)
* Model card / upstream docs:
  <https://k2-fsa.github.io/sherpa/onnx/kws/pretrained_models/index.html>
* License: Apache-2.0 (see the archive's `README.md`).
* Trained by icefall on GigaSpeech XL; zipformer transducer, chunk-16, BPE units,
  16 kHz input, 3.3 M parameters.

## Files in this directory

`gigaspeech_3_3m_2024_01_01/`

| File | Size | Purpose |
| --- | --- | --- |
| `encoder-epoch-12-avg-2-chunk-16-left-64.int8.onnx` | 4,807,159 B | encoder (int8) |
| `decoder-epoch-12-avg-2-chunk-16-left-64.onnx` | 1,063,189 B | decoder (fp32) |
| `joiner-epoch-12-avg-2-chunk-16-left-64.int8.onnx` | 163,380 B | joiner (int8) |
| `tokens.txt` | 5,006 B | 500 BPE token symbols, used by the spotter |
| `bpe.model` | 244,837 B | sentencepiece BPE model — **only** needed to regenerate `keywords.txt` |
| `metadata.json` | — | model name/version, per-file sizes and sha256 |

`keywords.txt` (this directory, next to the model folder) is the generated
keyword file handed to `KeywordSpotter`.

Not bundled: the release archive's `test_wavs/`, `keywords_raw.txt` and its own
`keywords.txt`, the fp32 encoder and fp32 joiner variants (the int8 copies are
bundled instead, decoder stays fp32).

## `keywords.txt` is generated — do not hand-edit

This model is BPE-based, so keywords are **token lines**, not plain words:
`KeywordSpotter` looks every whitespace-separated field up in `tokens.txt` and
**aborts the whole process** (`SHERPA_ONNX_EXIT(-1)`, "Cannot find ID for token
…") when a field is missing. That includes the `@label` field, which is why the
labels are single words (`@gerald`, `@hey_gerald`) rather than `@hey gerald`.

Current content (LF line endings, UTF-8):

```
▁G ER AL D :2.0 #0.35 @gerald
▁HE Y ▁G ER AL D :1.5 #0.40 @hey_gerald
```

`:2.0` / `:1.5` is the per-keyword boosting score, `#0.35` / `#0.40` the
triggering threshold (raise to reduce false alarms, lower for better recall),
and `@…` is the label the spotter returns in `KeywordResult.keyword`.

`PROCEED` is deliberately **not** a wake keyword: "proceed" is detected in the
AssemblyAI transcript of the already-open recording stream (so a single
microphone capture path stays in place).

## Regeneration

Input (`keywords_raw.txt`, kept outside the repo or in a scratch directory):

```
GERALD :2.0 #0.35 @gerald
HEY GERALD :1.5 #0.40 @hey_gerald
```

Steps (run from the repository root, Python 3.11+):

```powershell
python -m venv $env:TEMP\kws-tool\venv
$py = "$env:TEMP\kws-tool\venv\Scripts\python.exe"
& $py -m pip install sherpa-onnx sentencepiece pypinyin
# upstream script: https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/master/scripts/text2token.py
Invoke-WebRequest https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/master/scripts/text2token.py `
  -OutFile "$env:TEMP\kws-tool\text2token.py"

& $py "$env:TEMP\kws-tool\text2token.py" `
  --text "$env:TEMP\kws-tool\keywords_raw.txt" `
  --tokens assets/kws/gigaspeech_3_3m_2024_01_01/tokens.txt `
  --tokens-type bpe `
  --bpe-model assets/kws/gigaspeech_3_3m_2024_01_01/bpe.model `
  --output assets/kws/keywords.txt
```

Then normalise line endings to LF (`text2token.py` writes `\r\n` on Windows) and
re-validate that every token of every line exists in `tokens.txt`:

```powershell
(Get-Content -Raw assets/kws/keywords.txt) -replace "`r`n", "`n" |
  Set-Content -NoNewline assets/kws/keywords.txt
```

Validation (also done at runtime before the spotter is constructed) — save as
`$env:TEMP\kws-tool\validate_keywords.py` and run with `& $py <script>`:

```python
toks = {
    line.split()[0]
    for line in open('assets/kws/gigaspeech_3_3m_2024_01_01/tokens.txt', encoding='utf-8')
    if len(line.split()) == 2
}
for i, line in enumerate(open('assets/kws/keywords.txt', encoding='utf-8'), 1):
    body = [t for t in line.split() if t[0] not in ':#@']
    missing = [t for t in body if t not in toks]
    print(i, body, 'MISSING' if missing else 'ok', missing)
```

If you change the keyword set, also update the sha256/byte count of
`keywords.txt` in `gigaspeech_3_3m_2024_01_01/metadata.json`.

## Re-downloading the model

1. Download the archive from the URL above.
2. Extract it and copy the five files listed in the table into
   `assets/kws/gigaspeech_3_3m_2024_01_01/`.
3. Confirm the sha256 values in `metadata.json` still match; update them if a
   newer upstream archive is used.
4. Any change to file names, sizes or `keywords.txt` requires a matching
   update to `assets/kws/...` entries in `pubspec.yaml` and to the version
   constant used by the runtime extraction step
   (`%LOCALAPPDATA%\Gerald\kws\<version>`), so stale copies are replaced.
