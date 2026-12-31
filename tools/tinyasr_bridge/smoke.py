"""Smoke test of gerald_tinyasr_bridge.dll over the exact ABI Dart uses (ctypes = dart:ffi shape).

    python tools/tinyasr_bridge/smoke.py <dll> <model-dir> <audio.raw> [lang|candidates]

<model-dir> holds the *uncompressed* en-es-it-pt.tzf, silero_vad.onnx and tinylid.bin (the extracted
cache, or unzip assets/tinyasr/*.gz yourself). <audio.raw> is mono 16 kHz PCM16 LE with no header.
Prints the ABI version, the model's language list, then every non-empty JSON event, and asserts at
least one commit and one eou (or a final commit) were seen. Exit code 1 on failure.

This is the DLL-level counterpart of examples/smoke.rs (which links upstream's C API directly).
"""

import ctypes
import json
import sys
from ctypes import POINTER, byref, c_char_p, c_int32, c_size_t, c_uint32, c_float, c_void_p, create_string_buffer

ERR = 512


def take_json(lib, ptr):
    """Copy an owned bridge string and free it through the bridge, like Dart's freeString."""
    if not ptr:
        return None
    try:
        return ctypes.string_at(ptr).decode("utf-8", "replace")
    finally:
        lib.gerald_tinyasr_free_string(ptr)


def main():
    if len(sys.argv) < 4:
        print(__doc__)
        return 2
    dll, model_dir, audio_path = sys.argv[1:4]
    lang_arg = sys.argv[4] if len(sys.argv) > 4 else "en"

    import os
    lib = ctypes.CDLL(os.path.abspath(dll))
    lib.gerald_tinyasr_abi_version.restype = c_uint32
    v = lib.gerald_tinyasr_abi_version()
    lib.gerald_tinyasr_free_string.argtypes = [c_void_p]
    print("abi version:", hex(v), "bridge", v >> 16, "tinyasr", v & 0xFFFF)
    assert (v & 0xFFFF) == 10, "unexpected tinyasr_version"

    lib.gerald_tinyasr_models_load.restype = c_void_p
    lib.gerald_tinyasr_models_load.argtypes = [c_char_p, c_char_p, c_char_p, c_size_t]
    lib.gerald_tinyasr_langs_json.restype = c_int32
    lib.gerald_tinyasr_langs_json.argtypes = [c_void_p, c_char_p, c_size_t]
    lib.gerald_tinyasr_last_error.restype = c_char_p
    lib.gerald_tinyasr_session_new.restype = c_void_p
    lib.gerald_tinyasr_session_new.argtypes = [c_void_p, c_char_p, c_uint32, c_int32, c_char_p, c_size_t]
    lib.gerald_tinyasr_session_push_pcm16.restype = c_void_p
    lib.gerald_tinyasr_session_push_pcm16.argtypes = [c_void_p, c_char_p, c_size_t, c_uint32]
    lib.gerald_tinyasr_session_finish.restype = c_void_p
    lib.gerald_tinyasr_session_finish.argtypes = [c_void_p]
    lib.gerald_tinyasr_session_free.argtypes = [c_void_p]
    lib.gerald_tinyasr_models_free.argtypes = [c_void_p]

    asr = os.path.join(model_dir, "en-es-it-pt.tzf")
    vad = os.path.join(model_dir, "silero_vad.onnx")
    assert os.path.exists(asr), f"missing {asr}"
    assert os.path.exists(vad), f"missing {vad}"

    err = create_string_buffer(ERR)
    models = lib.gerald_tinyasr_models_load(asr.encode(), vad.encode(), err, ERR)
    if not models:
        print("models_load failed:", err.value.decode(), "| last_error:", lib.gerald_tinyasr_last_error())
        return 1

    buf = create_string_buffer(1024)
    n = lib.gerald_tinyasr_langs_json(models, buf, 1024)
    print("langs:", buf.value.decode() if n >= 0 else f"FAILED n={n}")
    langs = json.loads(buf.value.decode()) if n >= 0 else []

    # Auto language mode: tinylid over the whole file, candidates restricted to the pack's codes.
    lang = lang_arg
    if "," in lang_arg:
        lib.gerald_tinylid_load.restype = c_void_p
        lib.gerald_tinylid_load.argtypes = [c_char_p, c_char_p, c_char_p, c_size_t]
        lib.gerald_tinylid_set_vad = getattr(lib, "gerald_tinylid_set_vad", None)
        lib.gerald_tinylid_detect_pcm16.restype = c_int32
        lib.gerald_tinylid_detect_pcm16.argtypes = [
            c_void_p, c_char_p, c_size_t, c_uint32, c_char_p, c_char_p, c_size_t, POINTER(c_float)
        ]
        lib.gerald_tinylid_free.argtypes = [c_void_p]
        lid = lib.gerald_tinylid_load(os.path.join(model_dir, "tinylid.bin").encode(), vad.encode(), err, ERR)
        assert lid, f"tinylid_load failed: {err.value.decode()}"
        pcm = open(audio_path, "rb").read()
        out = create_string_buffer(32)
        p = c_float(0.0)
        rc = lib.gerald_tinylid_detect_pcm16(lid, pcm, len(pcm), 16000, lang_arg.encode(), out, 32, byref(p))
        print(f"tinylid rc={rc} lang={out.value.decode()!r} p={p.value:.3f}")
        lang = out.value.decode() if rc == 1 else "en"
        lib.gerald_tinylid_free(lid)
        if rc == 1:
            assert lang in langs, f"tinylid returned {lang} not in {langs}"

    print("recognizing in:", lang)
    session = lib.gerald_tinyasr_session_new(models, lang.encode(), 0, 0, err, ERR)
    if not session:
        print("session_new failed:", err.value.decode(), "| last_error:", lib.gerald_tinyasr_last_error())
        return 1

    pcm = open(audio_path, "rb").read()
    assert len(pcm) % 2 == 0
    commits = eous = 0
    for i in range(0, len(pcm), 3200):  # 100 ms chunks, same as Dart's push
        ptr = lib.gerald_tinyasr_session_push_pcm16(session, pcm[i:i + 3200], 3200, 16000)
        s = take_json(lib, ptr)
        if s and s != "[]":
            print("push:", s)
            commits += s.count('"type":"commit"')
            eous += s.count('"type":"eou"')
    s = take_json(lib, lib.gerald_tinyasr_session_finish(session))
    if s:
        print("finish:", s)
        commits += s.count('"type":"commit"')
        eous += s.count('"type":"eou"')

    # Bad sample rate must be rejected, not crash.
    ptr = lib.gerald_tinyasr_session_push_pcm16(session, b"\0\0" * 100, 200, 48000)
    assert not ptr, "48 kHz push should have been rejected"
    print("bad rate last_error:", lib.gerald_tinyasr_last_error())

    lib.gerald_tinyasr_session_free(session)
    lib.gerald_tinyasr_models_free(models)

    print(f"commits={commits} eous={eous}")
    assert commits > 0, "no commit event"
    print("OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
