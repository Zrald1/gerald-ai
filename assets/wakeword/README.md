# Gerald wake-word models (`assets/wakeword`)

Wake-word detection models for Gerald's two selectable wake phrases, in the
[wakekit](https://github.com/9zax/wakekit) / openWakeWord ONNX format.

| phrase | id | head | threshold |
|---|---|---|---|
| "Gerald" | `gerald` | `gerald.onnx` | `0.971` |
| "Hey Gerald" | `hey_gerald` | `hey_gerald.onnx` | `0.955` |

## What is in this folder

| file | size | role |
|---|---|---|
| `melspectrogram.onnx` | 1 087 958 B | frozen feature extractor, shared by both phrases |
| `embedding_model.onnx` | 1 328 103 B | frozen speech-embedding model, shared by both phrases |
| `gerald.onnx` | 415 224 B | trained head for "Gerald" |
| `hey_gerald.onnx` | 415 224 B | trained head for "Hey Gerald" |
| `manifest.json` | — | the source of truth: ids, filenames, measured thresholds, eval metadata |
| `LICENSE`, `NOTICE` | — | upstream Apache-2.0 licence and attribution |
| `training_report.md` | — | how the heads were trained and what the numbers mean |

The two shared models are byte-identical copies of the wakekit `melspectrogram.onnx` and
`embedding_model.onnx` and are never retrained. A new wake phrase is one trained head plus one
manifest entry — no code change.

SHA-256 (also recorded in `manifest.json`):

```
melspectrogram.onnx   ba2b0e0f8b7b875369a2c89cb13360ff53bac436f2895cced9f479fa65eb176f
embedding_model.onnx  ba754db3cd768a524c655ea90655ee5e6055a43b8dfd29366a11e93716ae9e51
gerald.onnx           1ac3e67094ecf58cddbbcf22855f677205d45bcc883cb296c9e1082147a15571
hey_gerald.onnx       7524b12d8877c25188514dcc6771825f5f68bae9c2a406bc9f5fb47714760b66
```

## How the runtime uses it

Three ONNX models chained on 16 kHz mono float audio, 80 ms steps (1280 samples plus 480 of
history), exactly as wakekit's streaming worker does:

1. `melspectrogram.onnx` turns an audio window into 32-bin mel frames, then each value is
   rescaled with openWakeWord's fixed `v / 10 + 2`.
2. `embedding_model.onnx` turns 76 mel frames into a 96-dimensional embedding.
3. The selected head scores the last 16 embeddings (the 2 s window the head was trained on) and
   returns one probability per step.

`manifest.json` is the source of truth for **which file to load and what threshold to use**.
The thresholds are per model because each head puts its positives and negatives in a different
place.

## Threshold semantics

A `threshold` here is a raw head score, measured on held-out clips (see `training_report.md`).
It is **not** the user-facing sensitivity setting. Gerald's persisted wake sensitivity is
centred at `0.25` and is mapped onto the manifest threshold by the app, so `0.25` means "use
the measured threshold as-is", lower is more permissive and higher is stricter.

Do not move these numbers by hand. They were picked by sweeping held-out clips; if a model
misses or false-fires in real use, add the failing clip to the corpus and retrain.

## Known confusables

Both heads are reliable on ordinary speech and on each other's phrase. Both respond to names
that **start with** the wake word:

- `gerald` fires on "Geraldine", "Geraldo", "Geralyn", "Derald" and sometimes "Jarrod".
- `hey_gerald` fires on "Hey Geraldine", "Hey Geraldo", and occasionally "Hey Jared" /
  "Hey Cheryl".

That is a limit of the frozen embedding features on a two-voice synthetic corpus, not a bug in
the threshold: those confusables score inside the same 0.97 band as the positives. More
confusable prosody variations and real microphone captures are the way to harden it.

## Provenance and caveats

- Head architecture, trainer and feature pipeline: wakekit (Apache-2.0), itself compatible with
  [openWakeWord](https://github.com/dscripka/openWakeWord). See `LICENSE` and `NOTICE`.
- Both heads were trained **from synthetic voices only** — two installed text-to-speech voices,
  varied over repetition rate and pitch. There is no real microphone recording in the corpus
  and no unseen speaker: the held-out suite is held-out *prosody*, not held-out people.
- No number here predicts false fires per hour in a real room. Measure that with the app's
  wake diagnostics and feed any real captures back into training.

## Regenerating

The reproducible training workspace is `tools/wake_word_training/`. From that directory:

```sh
npm install
python -m pip install -r requirements.txt
python scripts/build_corpus.py all
node scripts/featurize.mjs corpus/gerald features/gerald
python scripts/train.py features/gerald models/gerald.onnx --base models/lada.onnx --neg-weight 20 --label-smooth 0.03
node scripts/featurize.mjs corpus/hey_gerald features/hey_gerald
python scripts/train.py features/hey_gerald models/hey_gerald.onnx --base models/lada.onnx --neg-weight 20 --label-smooth 0.03
node scripts/eval.mjs eval/clips/gerald models/gerald.onnx 0.971
node scripts/eval.mjs eval/clips/hey_gerald models/hey_gerald.onnx 0.955
```

Then copy `models/gerald.onnx` and `models/hey_gerald.onnx` here and update the thresholds in
`manifest.json` if the sweep says so. `training_report.md` records the exact commands, corpus and
feature counts, the threshold sweep and the limitations from this build; `scripts/build_corpus.py`
documents the corpus and prosody grids in its module docstring.

Note that the threshold must be re-measured, never copied, after any retrain: `gerald`'s held-out
positives peak between 0.972 and 0.977, so a shift in score scale moves the operating point out
from under the current number.
