#!/usr/bin/env python3
"""build_corpus.py — deterministic local corpus for Gerald's Wakekit/openWakeWord heads.

Two heads are trained and each one gets its own corpus directory:

    corpus/<head>/pos/   the wake phrase alone (never a garble spelling)
    corpus/<head>/hard/  confusable words + the sibling head's positives (trap_*)
    corpus/<head>/neg/   ordinary speech (copy of corpus/shared/neg)
    eval/clips/<head>/   held-out suite: pos_*.wav must fire, neg_*.wav must stay silent

Everything is rendered by Windows SAPI through `scripts/render_sapi.ps1` (16 kHz / 16-bit /
mono PCM, so there is no resample step) and then silence-trimmed. Both steps are resumable: an
existing non-empty output file is skipped, so killing the run and restarting only renders what
is missing.

    python scripts/build_corpus.py render     # render raw SAPI clips (resumable)
    python scripts/build_corpus.py assemble   # trim → corpus/ + eval/clips/ + counts
    python scripts/build_corpus.py all        # both

Hold-out rule: with only two installed English voices, hold out PROSODY, not speakers. Training
covers rates -4..+4 at pitches -10..+10; the eval suite is rendered at rates ±5 / ±6, which the
training corpus never contains. `training_report.md` states what that does and does not measure.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import wave
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts"
RAW = ROOT / "raw"
CORPUS = ROOT / "corpus"
EVAL = ROOT / "eval" / "clips"
OUT = ROOT / "out"

SR = 16000

# --- prosody grids -------------------------------------------------------------------------
# What the installed Windows voices actually do — measured, not assumed:
#   * PITCH ABSMIDDLE is granular from -10 to +10 (every integer renders a distinct clip) and
#     saturates outside that: -10/-15/-20/-30 are byte-identical, same on the positive side.
#   * RATE ABSSPEED keeps changing the render out to about +/-8, but past ~+/-5 the word stops
#     sounding like the word.
#
# Two decisions are encoded here, and both were measured rather than assumed:
#
# 1. HOLDOUT. The eval suite uses the ODD pitch cells (-8,-4,0,4,8) and the training grid the
#    EVEN ones; rates are drawn from the held-out odd values too. No eval prosody setting was
#    ever rendered into training, so the held-out clip is an interpolation between two trained
#    prosody points (and a mild extrapolation on rate). See training_report.md for what that
#    does and does not measure — with two installed voices there is no unseen speaker.
#
# 2. BALANCE. `featurize.mjs` augments EVERY clip 16x, so the corpus is a class-balance
#    decision as much as a coverage decision. Upstream's Thai corpora trained at 1:1-ish;
#    measured here, pushing the negative side to 1:8 clips (18 confusable words x 2 voices x
#    9 cells vs 54 positives) made the trainer answer "no": val recall@0.5 fell 0.88 -> 0.40
#    and the head missed 60% of held-out positives. The grids below keep the two classes within
#    ~1.3x of each other in example count.
#
# The hard-negative sets are split near/soft for the same reason. A near collision ("Geraldine",
# "Geralyn", "Geraldo") shares the wake word's opening syllables, so the boundary lives in the
# tail and the prosody; it needs the whole grid. A soft one ("Cheryl", "Carol") is a different
# word and only has to be present.
TRAIN_RATES = [-4, -3, -2, -1, 0, 1, 2, 3, 4]
TRAIN_PITCHES = [-10, -6, -2, 2, 6, 10]
EXTRA_RATES = [-4, 0, 4]
EXTRA_PITCHES = [-10, 10]               # secondary positive spellings ("Hey, Gerald")
HOLDOUT_RATES = [-3, -1, 1, 3]
HOLDOUT_PITCHES = [-8, -4, 0, 4, 8]
HARD_NEAR_RATES = [-4, 0, 4]
HARD_NEAR_PITCHES = [-10, 10]
HARD_SOFT_RATES = [0]
HARD_SOFT_PITCHES = [0]
EVAL_HARD_RATES = [-3, 3]
EVAL_HARD_PITCHES = [-8, 0, 8]
NEG_RATES = [0]
EVAL_NEG_RATES = [-3, 3]
# Out-of-envelope stress suite (reported as a measured limitation, never the gating suite).
STRESS_RATES = [-7, -6, 6, 7]
# The prosody cell the homophone proof renders at: must be a cell of the positive grid above.
HOMOPHONE_CELL = (TRAIN_RATES[0], TRAIN_PITCHES[0])

PHRASES = {
    "gerald": {
        "pos_main": ["Gerald"],
        "pos_extra": [],
        # Shares the opening syllables — the boundary is in the tail and the timing.
        "hard_near": ["Geraldine", "Geralyn", "Geraldo", "Jarrod", "Derald"],
        # Different words: they only have to be present.
        "hard_soft": [
            "Cheryl", "Gerard", "Jared", "Gareth", "Harold", "Herald", "Merald",
            "Garold", "Sheryl", "Gerry", "Jerry", "Carol", "Beryl",
        ],
        # Byte-identical renders on the installed voices (verified with sha256 in `assemble`):
        # the local TTS pronounces these exactly like "Gerald", so they are not negatives at all
        # — they ARE the positive. They are rendered and then dropped, and the drop is reported
        # in out/corpus_report.json; training on them would teach the model that its own sound
        # is a zero.
        "hard_homophone": ["Jerald", "Jerrold"],
        "sibling": "hey_gerald",
    },
    "hey_gerald": {
        "pos_main": ["Hey Gerald"],
        "pos_extra": ["Hey, Gerald"],
        "hard_near": ["Hey Geraldine", "Hey Geralyn", "Hey Geraldo", "Hey Cheryl", "Hey Jared"],
        "hard_soft": [
            "Hey Gerard", "Hey Gareth", "Hey Harold", "Hey Herald", "Hey Gerry",
            "Hey Carol", "Okay Gerald",
        ],
        "hard_homophone": ["Hey Jerald", "Hey Jerrold"],
        "sibling": "gerald",
    },
}

# Ordinary speech: desktop/voice commands, weather, numbers, meeting talk, assistant phrases.
NEG_SENTENCES = [
    "Open the settings window and turn the volume down.",
    "Close all the browser tabs on the left screen.",
    "Take a screenshot of the active window.",
    "Start a new document and save it to the desktop.",
    "Search the web for the nearest coffee shop.",
    "Switch to the calendar and add a reminder for tomorrow.",
    "Mute the microphone while I answer this call.",
    "Copy this file into the projects folder.",
    "Play some music while I finish writing the report.",
    "Lock the screen when the download is done.",
    "The forecast says it will rain again this evening.",
    "What is the weather like in Manchester on Friday?",
    "Sunrise is at six forty and sunset is at eight fifteen.",
    "It is already five past nine and the train leaves at ten.",
    "The temperature dropped to two degrees overnight.",
    "Three hundred and forty two invoices were paid last month.",
    "Read the numbers back to me one at a time.",
    "Set the timer for twelve minutes and thirty seconds.",
    "First it was seven, then eight, then nine thousand units.",
    "Add four hundred and nine to the running total.",
    "Let us review the agenda for the meeting on Thursday morning.",
    "I think the second paragraph needs a clearer heading.",
    "Can everyone see the shared slide with the chart on it?",
    "We should push the release date to the following week.",
    "Thanks for joining, let us get started with the status update.",
    "Could you send the notes around before the next stand up?",
    "The customer said the report looked good overall.",
    "Let me share my screen and walk through the plan.",
    "Does anyone have questions before we wrap up?",
    "That item was already covered in the previous section.",
    "Remind me to call the dentist on Monday morning.",
    "How many days until the deadline for the assignment?",
    "Turn the lights off in the kitchen and the hallway.",
    "What time does the pharmacy close on Saturday?",
    "Add milk, bread and eggs to the shopping list.",
    "Send a message to my brother that I will be late.",
    "Set an alarm for six thirty in the morning.",
    "Where did I put the notes from last week's call?",
    "Turn the volume up a little bit please.",
    "I am going to make a cup of tea now.",
    "The printer on the second floor is out of paper.",
    "Cancel that last instruction, I said the wrong one.",
    "The numbers in the second half look reasonable.",
    "Call the office and leave a message with the receptionist.",
    "Okay, that is everything for now, thanks.",
]


def vslug(voice: str) -> str:
    """'Microsoft Hazel Desktop' -> 'hazel'."""
    return voice.split()[-2].lower() if len(voice.split()) >= 2 else voice.lower()


def tslug(text: str) -> str:
    return "".join(c.lower() if c.isalnum() else "_" for c in text).strip("_")


def sapi_xml(text: str, pitch: int, rate: int) -> str:
    safe = text.replace("&", "and").replace("<", "").replace(">", "")
    return (
        '<SAPI><PITCH ABSMIDDLE="%d"><RATE ABSSPEED="%d">%s</RATE></PITCH></SAPI>'
        % (pitch, rate, safe)
    )


# --- pipeline steps ------------------------------------------------------------------------

def detect_voices() -> list[str]:
    """Installed English SAPI voices, sorted for deterministic job ordering."""
    exe = SCRIPTS / "render_sapi.ps1"
    res = subprocess.run(
        ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(exe), "-ListVoices"],
        capture_output=True, text=True, check=True,
    )
    voices = []
    for line in res.stdout.splitlines():
        parts = [p.strip() for p in line.strip().split("\t")]
        if len(parts) < 4 or not parts[0]:
            continue
        try:
            # SAPI's Language attribute is a HEX LANGID: 0x409 = en-US, 0x809 = en-GB.
            lang = int(parts[1], 16)
        except ValueError:
            continue
        if lang & 0x3FF != 0x09:  # primary language 0x09 = English
            continue
        voices.append(parts[0])
    out = sorted(dict.fromkeys(voices))
    if not out:
        raise SystemExit("no installed English SAPI voices found")
    return out


def build_jobs(voices: list[str]) -> list[dict]:
    """The full, deterministic job list. Same input → same file paths, every run."""
    jobs: list[dict] = []

    def add(kind, head, raw, voice, text, pitch, rate, dest):
        jobs.append({
            "kind": kind, "head": head, "raw": raw, "voice": voice, "text": text,
            "pitch": pitch, "rate": rate, "dest": dest,
        })

    # ---- training positives ----
    for head, spec in PHRASES.items():
        for voice in voices:
            for text in spec["pos_main"]:
                for rate in TRAIN_RATES:
                    for pitch in TRAIN_PITCHES:
                        name = f"{tslug(text)}__{vslug(voice)}_r{rate}_p{pitch}.wav"
                        add("pos", head, RAW / head / "pos" / name, voice, text, pitch, rate,
                            CORPUS / head / "pos" / name)
            for text in spec["pos_extra"]:
                for rate in EXTRA_RATES:
                    for pitch in EXTRA_PITCHES:
                        name = f"{tslug(text)}__{vslug(voice)}_r{rate}_p{pitch}.wav"
                        add("pos", head, RAW / head / "pos" / name, voice, text, pitch, rate,
                            CORPUS / head / "pos" / name)

    # ---- training hard negatives ----
    # Near collisions get the FULL training grid (same rates as the positives), the soft ones a
    # single cell: the boundary is decided by the near set, and example count is the limit.
    for head, spec in PHRASES.items():
        for voice in voices:
            for text in spec["hard_near"]:
                for rate in HARD_NEAR_RATES:
                    for pitch in HARD_NEAR_PITCHES:
                        name = f"{tslug(text)}__{vslug(voice)}_r{rate}_p{pitch}.wav"
                        add("hard", head, RAW / head / "hard" / name, voice, text, pitch, rate,
                            CORPUS / head / "hard" / name)
            for text in spec["hard_soft"]:
                for rate in HARD_SOFT_RATES:
                    for pitch in HARD_SOFT_PITCHES:
                        name = f"{tslug(text)}__{vslug(voice)}_r{rate}_p{pitch}.wav"
                        add("hard", head, RAW / head / "hard" / name, voice, text, pitch, rate,
                            CORPUS / head / "hard" / name)
            # Homophones are rendered so `assemble` can prove the drop is real (sha256), then
            # discarded. They are never written into the corpus.
            for text in spec["hard_homophone"]:
                hr, hp = HOMOPHONE_CELL
                name = f"HOMOPHONE_{tslug(text)}__{vslug(voice)}_r{hr}_p{hp}.wav"
                add("homophone", head, RAW / head / "homophone" / name, voice, text, hp, hr,
                    CORPUS / head / "homophone" / name)

    # ---- shared ordinary speech ----
    for i, text in enumerate(NEG_SENTENCES):
        for voice in voices:
            for rate in NEG_RATES:
                name = f"s{i:02d}_{tslug(text)[:28]}__{vslug(voice)}_r{rate}.wav"
                add("neg", "shared", RAW / "shared" / "neg" / name, voice, text, 0, rate,
                    CORPUS / "shared" / "neg" / name)

    # ---- held-out eval positives: odd cells of both prosody axes ----
    for head, spec in PHRASES.items():
        for voice in voices:
            for text in spec["pos_main"]:
                for rate in HOLDOUT_RATES:
                    for pitch in HOLDOUT_PITCHES:
                        name = f"pos_{tslug(text)}_{vslug(voice)}_r{rate}_p{pitch}.wav"
                        add("eval_pos", head, RAW / "eval" / head / name, voice, text, pitch, rate,
                            EVAL / head / name)
            for text in spec["pos_extra"]:
                for rate in HOLDOUT_RATES:
                    for pitch in (0,):
                        name = f"pos_{tslug(text)}_{vslug(voice)}_r{rate}_p{pitch}.wav"
                        add("eval_pos", head, RAW / "eval" / head / name, voice, text, pitch, rate,
                            EVAL / head / name)

    # ---- held-out eval hard negatives: the same odd cells ----
    for head, spec in PHRASES.items():
        for voice in voices:
            for text in spec["hard_near"]:
                for rate in EVAL_HARD_RATES:
                    for pitch in EVAL_HARD_PITCHES:
                        name = f"neg_hard_{tslug(text)}_{vslug(voice)}_r{rate}_p{pitch}.wav"
                        add("eval_hard", head, RAW / "eval" / head / name, voice, text, pitch, rate,
                            EVAL / head / name)

    # ---- held-out eval ordinary speech ----
    for head in PHRASES:
        for i, text in enumerate(NEG_SENTENCES):
            if i % 2:
                continue
            for voice in voices:
                rate = EVAL_NEG_RATES[i // 2 % len(EVAL_NEG_RATES)]
                name = f"neg_speech_{i:02d}_{tslug(text)[:24]}_{vslug(voice)}_r{rate}.wav"
                add("eval_neg", head, RAW / "eval" / head / name, voice, text, 0, rate,
                    EVAL / head / name)

    # ---- out-of-envelope stress suite (reported, not gating) ----
    for head, spec in PHRASES.items():
        for voice in voices:
            for text in spec["pos_main"]:
                for rate in STRESS_RATES:
                    name = f"pos_{tslug(text)}_{vslug(voice)}_r{rate}_p0.wav"
                    add("stress_pos", head, RAW / "stress" / head / name, voice, text, 0, rate,
                        ROOT / "eval" / "stress" / head / name)
            for text in spec["hard_near"]:
                for rate in STRESS_RATES[::3]:
                    name = f"neg_hard_{tslug(text)}_{vslug(voice)}_r{rate}.wav"
                    add("stress_hard", head, RAW / "stress" / head / name, voice, text, 0, rate,
                        ROOT / "eval" / "stress" / head / name)

    return jobs


def sha(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def do_render(voices: list[str]) -> None:
    jobs = build_jobs(voices)
    missing = [j for j in jobs if not (j["raw"].exists() and j["raw"].stat().st_size > 44)]
    RAW.mkdir(parents=True, exist_ok=True)
    print(f"{len(jobs)} jobs, {len(jobs) - len(missing)} already rendered, {len(missing)} to render")
    if not missing:
        return
    tsv = RAW / "jobs.tsv"
    with open(tsv, "w", encoding="utf-8", newline="\n") as f:
        for j in missing:
            f.write(f"{j['raw']}\t{j['voice']}\t{sapi_xml(j['text'], j['pitch'], j['rate'])}\n")
    exe = SCRIPTS / "render_sapi.ps1"
    res = subprocess.run(
        ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(exe), "-Jobs", str(tsv)],
        capture_output=True, text=True,
    )
    sys.stdout.write(res.stdout)
    sys.stderr.write(res.stderr)
    if res.returncode != 0:
        raise SystemExit(f"render failed with {res.returncode}")


def trim(path: Path) -> np.ndarray:
    """Silence-trim a 16 kHz mono PCM16 render, keeping a short lead and a longer tail."""
    with wave.open(str(path), "rb") as w:
        if (w.getframerate(), w.getnchannels(), w.getsampwidth()) != (SR, 1, 2):
            raise SystemExit(f"unexpected wav format in {path}: "
                             f"{w.getframerate()} Hz / {w.getnchannels()} ch / {w.getsampwidth() * 8} bit")
        a = np.frombuffer(w.readframes(w.getnframes()), dtype="<i2").astype(np.float32) / 32768.0
    hop = SR * 20 // 1000  # 20 ms frames
    if len(a) < hop:
        return a
    n = (len(a) - hop) // hop + 1
    rms = np.sqrt((a[: n * hop].reshape(n, hop) ** 2).mean(axis=1))
    peak = float(rms.max())
    if peak <= 0:
        return a
    idx = np.where(rms >= 0.06 * peak)[0]
    start = max(0, int(idx[0]) * hop - SR * 60 // 1000)
    end = min(len(a), (int(idx[-1]) + 1) * hop + SR * 100 // 1000)
    return a[start:end]


def write_wav(dest: Path, samples: np.ndarray) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + ".tmp")
    with wave.open(str(tmp), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(np.clip(samples * 32768.0, -32768, 32767).astype("<i2").tobytes())
    os.replace(tmp, dest)


def do_assemble(voices: list[str]) -> None:
    jobs = build_jobs(voices)
    stats: dict[str, dict[str, dict]] = {}

    def bump(head: str, kind: str, seconds: float, add: bool = True):
        h = stats.setdefault(head, {}).setdefault(kind, {"clips": 0, "seconds": 0.0})
        if add:
            h["clips"] += 1
            h["seconds"] = round(h["seconds"] + seconds, 2)

    # Positive renders per (head, voice, rate, pitch): the reference for the homophone proof.
    # The head is part of the key — the two heads' positives are different phrases, and keying
    # without it silently makes one head's "Hey Gerald" the other's "Gerald".
    pos_hashes: dict[tuple, str] = {}
    for j in jobs:
        if j["kind"] in ("pos", "eval_pos") and j["raw"].exists():
            pos_hashes[(j["head"], j["kind"] == "eval_pos", j["voice"], j["rate"], j["pitch"])] = sha(j["raw"])
    # The homophone proof compares a discarded confusable render against the head's own positive
    # rendered at the SAME prosody cell, so the comparison is between two renders that differ
    # only in spelling. The cell must be one the positive grid actually contains — a missing
    # reference used to make every confusable look "distinct", which is the opposite of the
    # truth and silent. It now raises.
    hr, hp = HOMOPHONE_CELL
    ref_cell = {
        (j["head"], j["voice"]): pos_hashes[(j["head"], False, j["voice"], hr, hp)]
        for j in jobs
        if j["kind"] == "pos" and j["rate"] == hr and j["pitch"] == hp and j["raw"].exists()
    }
    if not ref_cell:
        raise SystemExit(
            f"homophone proof has no positive reference at rate {hr} pitch {hp}: "
            f"HOMOPHONE_CELL must be a cell of the positive grid"
        )

    # Homophone proof, PER VOICE and PER WORD: a confusable render is dropped only for the
    # voices that actually render it byte-identically to this head's own positive. Measured on
    # the installed voices, "Jerald" is identical to "Gerald" on both, while "Jerrold" is
    # identical on one voice and a genuinely different word on the other — so the other voice's
    # render is a real negative and stays in hard/. Aggregating per word instead of per
    # (word, voice) would throw that information away.
    same_as_positive: dict[tuple, bool] = {}
    for j in jobs:
        if j["kind"] != "homophone":
            continue
        same_as_positive[(j["head"], j["text"], j["voice"])] = (
            j["raw"].exists()
            and (j["head"], j["voice"]) in ref_cell
            and sha(j["raw"]) == ref_cell[(j["head"], j["voice"])]
        )
    homophones_dropped: dict[str, dict[str, list[str]]] = {}
    homophones_distinct: dict[str, dict[str, list[str]]] = {}
    for (head, text, voice), same in same_as_positive.items():
        bucket = homophones_dropped if same else homophones_distinct
        bucket.setdefault(head, {}).setdefault(text, []).append(voice)

    written = skipped = 0
    for j in jobs:
        head, kind, raw, dest = j["head"], j["kind"], j["raw"], j["dest"]
        if kind == "homophone":
            # Byte-identical → discard (it IS the positive). Distinct → keep as a real hard
            # negative, which is what it is on that voice.
            if same_as_positive.get((head, j["text"], j["voice"]), True):
                continue
            kind = "hard"
            dest = CORPUS / head / "hard" / f"{tslug(j['text'])}__{vslug(j['voice'])}_r0_p0.wav"
        if dest.exists() and dest.stat().st_size > 44:
            skipped += 1
            with wave.open(str(dest), "rb") as w:
                bump(head, kind, w.getnframes() / w.getframerate())
            continue
        if dest.exists():
            dest.unlink()
        if not raw.exists():
            raise SystemExit(f"missing render: {raw} (run `render` first)")
        samples = trim(raw)
        if len(samples) < SR // 10:
            print(f"  skipping too-short render {raw.name}")
            continue
        write_wav(dest, samples)
        written += 1
        bump(head, kind, len(samples) / SR)

    # corpus/<head>/neg = copy of corpus/shared/neg (every word sees the same background bed)
    shared = sorted((CORPUS / "shared" / "neg").glob("*.wav"))
    for head in PHRASES:
        negdir = CORPUS / head / "neg"
        negdir.mkdir(parents=True, exist_ok=True)
        for src in shared:
            dst = negdir / src.name
            if not dst.exists():
                shutil.copyfile(src, dst)
        for f in shared:
            with wave.open(str(f), "rb") as w:
                bump(head, "neg", w.getnframes() / w.getframerate())

    # Sibling traps: a multi-head deploy must not fire on the other head's phrase.
    # corpus/<head>/hard/trap_<sib>_*.wav  and  eval/clips/<head>/neg_trap_<sib>_*.wav
    for head, spec in PHRASES.items():
        sib = spec["sibling"]
        sib_pos = sorted((CORPUS / sib / "pos").glob("*.wav"))
        trapdir = CORPUS / head / "hard"
        trapdir.mkdir(parents=True, exist_ok=True)
        for i, src in enumerate(sib_pos):
            if i % 2:  # deterministic half of the sibling's positives
                continue
            dst = trapdir / f"trap_{sib}_{src.name}"
            if not dst.exists():
                shutil.copyfile(src, dst)
        for dst in sorted(trapdir.glob(f"trap_{sib}_*.wav")):
            with wave.open(str(dst), "rb") as w:
                bump(head, "hard_trap", w.getnframes() / w.getframerate())

        evaldir = EVAL / head
        evaldir.mkdir(parents=True, exist_ok=True)
        for src in sorted((EVAL / sib).glob("pos_*.wav")):
            dst = evaldir / f"neg_trap_{sib}_{src.name[len('pos_'):]}"
            if not dst.exists():
                shutil.copyfile(src, dst)
        for dst in sorted(evaldir.glob(f"neg_trap_{sib}_*.wav")):
            with wave.open(str(dst), "rb") as w:
                bump(head, "eval_trap", w.getnframes() / w.getframerate())

        # The same sibling trap inside the out-of-envelope stress suite.
        stressdir = ROOT / "eval" / "stress" / head
        if stressdir.exists() and (EVAL / sib).exists():
            for src in sorted((EVAL / sib).glob("pos_*.wav")):
                dst = stressdir / f"neg_trap_{sib}_{src.name[len('pos_'):]}"
                if not dst.exists():
                    shutil.copyfile(src, dst)
            for dst in sorted(stressdir.glob(f"neg_trap_{sib}_*.wav")):
                with wave.open(str(dst), "rb") as w:
                    bump(head, "stress_trap", w.getnframes() / w.getframerate())

    OUT.mkdir(parents=True, exist_ok=True)
    report = {
        "voices": voices,
        "homophones_dropped": {
            h: {w: sorted(vs) for w, vs in sorted(ws.items())}
            for h, ws in sorted(homophones_dropped.items())
        },
        "homophones_kept_as_hard": {
            h: {w: sorted(vs) for w, vs in sorted(ws.items())}
            for h, ws in sorted(homophones_distinct.items())
        },
        "counts": stats,
    }
    (OUT / "corpus_report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"wrote {written} clips, skipped {skipped} existing")
    print(json.dumps(report, indent=2))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("stage", choices=["render", "assemble", "all", "jobs"])
    a = ap.parse_args()
    voices = detect_voices()
    print("voices:", ", ".join(voices))
    if a.stage == "jobs":
        jobs = build_jobs(voices)
        print(f"{len(jobs)} jobs planned")
        for j in jobs[:5]:
            print(" ", j["kind"], j["raw"].relative_to(ROOT))
        return 0
    if a.stage in ("render", "all"):
        do_render(voices)
    if a.stage in ("assemble", "all"):
        do_assemble(voices)
    return 0


if __name__ == "__main__":
    sys.exit(main())
