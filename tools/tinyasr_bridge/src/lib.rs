//! Gerald Overlay's narrow bridge over the TinyASR C API (local speech-to-text).
//!
//! Upstream (`tinyasr`, pinned in `Cargo.toml`) builds `rlib` + `staticlib` only and returns JSON
//! strings that are **owned by the session and die on its next call**. Dart cannot use either, so
//! this `cdylib`:
//!
//! * copies every upstream JSON string into a `CString` the bridge owns — free it only with
//!   [`gerald_tinyasr_free_string`];
//! * converts PCM16 LE microphone bytes (what Gerald captures) to mono f32 in `[-1, 1]` and rejects
//!   any sample rate other than 16 kHz;
//! * turns every failure into a message in [`gerald_tinyasr_last_error`] instead of a crash;
//! * enforces TinyASR's "exactly one language per recognition" rule up front.
//!
//! No threading is added here: one session per handle, called from one thread at a time (upstream:
//! "not thread-safe per object"; models are read-only and may serve several sessions).

#![allow(unsafe_code)]

use std::cell::RefCell;
use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::Mutex;

/// Upstream's `tinyasr.h` C API. Only the entry points the bridge uses are declared; the symbols
/// come from the `tinyasr` rlib linked into this cdylib (`extern crate tinyasr` below keeps the
/// linker from dropping it, since nothing in this crate calls its Rust API directly).
mod raw {
    use core::ffi::{c_char, c_void};

    pub type Models = c_void;
    pub type Session = c_void;
    pub type Lid = c_void;

    extern "C" {
        pub fn tinyasr_version() -> u32;
        pub fn tinyasr_load_file(
            asr_path: *const c_char,
            vad_path: *const c_char,
            err: *mut c_char,
            err_len: usize,
        ) -> *mut Models;
        pub fn tinyasr_set_para_file(
            m: *mut Models,
            para_path: *const c_char,
            err: *mut c_char,
            err_len: usize,
        ) -> i32;
        pub fn tinyasr_free(m: *mut Models);
        pub fn tinyasr_chunk_ms(m: *const Models) -> u32;
        pub fn tinyasr_lang_count(m: *const Models) -> u32;
        pub fn tinyasr_lang(m: *const Models, i: u32) -> *const c_char;
        pub fn tinyasr_session_new(
            m: *const Models,
            lang: *const c_char,
            clock: *const c_void,
            beam: u32,
            low_cpu: i32,
            err: *mut c_char,
            err_len: usize,
        ) -> *mut Session;
        pub fn tinyasr_session_push(s: *mut Session, pcm: *const f32, n: usize) -> *const c_char;
        pub fn tinyasr_session_finish(s: *mut Session) -> *const c_char;
        pub fn tinyasr_session_lang(s: *const Session) -> *const c_char;
        pub fn tinyasr_session_free(s: *mut Session);

        pub fn tinylid_load(model: *const u8, len: usize) -> *mut Lid;
        pub fn tinylid_free(m: *mut Lid);
        pub fn tinylid_set_vad(m: *mut Lid, vad: *const u8, len: usize) -> i32;
        pub fn tinylid_detect(
            m: *const Lid,
            audio: *const f32,
            n: usize,
            candidates: *const c_char,
            lang_out: *mut c_char,
            lang_len: usize,
            p_out: *mut f32,
        ) -> i32;
    }
}

// Keeps the upstream rlib on the link line: its `#[no_mangle]` C symbols are the ones declared in
// `mod raw` above, so no Rust-level call into it is ever written.
extern crate tinyasr;

/// The bridge's own ABI revision, packed with `tinyasr_version()` into
/// [`gerald_tinyasr_abi_version`] as `(BRIDGE_ABI << 16) | tinyasr_version`.
const BRIDGE_ABI: u32 = 1;

/// The only sample rate TinyASR accepts (`tinyasr::SAMPLE_RATE`).
const SAMPLE_RATE: u32 = 16_000;

/// Size of the `err` buffers Dart passes to the loading entry points (mirrors upstream's docs).
const ERR_BUF: usize = 512;

/// Process-global last bridge-level failure. Dart reads it right after a call returned `NULL`/`0`;
/// it is cleared at the start of every bridge call that can set it, so a stale message never
/// survives into an unrelated failure.
static LAST_ERROR: Mutex<Option<CString>> = Mutex::new(None);

fn set_last_error(msg: &str) {
    // Keep the message printable: it crosses the ABI as a C string.
    let clean: String = msg.chars().filter(|c| *c != '\0').collect();
    if let Ok(mut slot) = LAST_ERROR.lock() {
        *slot = CString::new(clean).ok();
    }
}

fn clear_last_error() {
    if let Ok(mut slot) = LAST_ERROR.lock() {
        *slot = None;
    }
}

/// Reads a NUL-terminated UTF-8 argument. `None` for null; empty for invalid UTF-8 (the same
/// convention upstream uses, so a bad path becomes an ordinary "no model" error downstream).
unsafe fn arg_str<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        return None;
    }
    Some(unsafe { CStr::from_ptr(p) }.to_str().unwrap_or(""))
}

/// Copies a borrowed string into a `CString` the caller (Dart) owns, or `NULL` on an interior NUL
/// (which upstream JSON never contains: it escapes control characters).
fn owned_cstring(s: &str) -> *mut c_char {
    match CString::new(s) {
        Ok(c) => c.into_raw(),
        Err(_) => {
            set_last_error("tinyasr returned a string with an interior NUL byte");
            std::ptr::null_mut()
        }
    }
}

/// Copies the string returned by `f` into bridge-owned memory. Upstream's pointer (if any) is read
/// immediately, before anything else can touch the object it belongs to.
unsafe fn own_upstream_json(p: *const c_char) -> *mut c_char {
    if p.is_null() {
        return std::ptr::null_mut();
    }
    let s = unsafe { CStr::from_ptr(p) }.to_str().unwrap_or("");
    owned_cstring(s)
}

/// A `{`...`}` copy of an upstream `err` buffer: writes `err_len` bytes at `err` and returns the
/// text, so the bridge can report the same reason through [`gerald_tinyasr_last_error`] too.
unsafe fn take_err(err: *mut c_char, err_len: usize) -> String {
    if err.is_null() || err_len == 0 {
        return String::new();
    }
    let text = unsafe { CStr::from_ptr(err) }.to_string_lossy().into_owned();
    text
}

/// Upstream-style error buffer for the bridge's own checks: NUL-terminated, truncated on a char
/// boundary, `err_len` bytes at `err`.
unsafe fn put_err(msg: &str, err: *mut c_char, err_len: usize) {
    set_last_error(msg);
    if err.is_null() || err_len == 0 {
        return;
    }
    let mut n = msg.len().min(err_len - 1);
    while n > 0 && !msg.is_char_boundary(n) {
        n -= 1;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(msg.as_ptr(), err as *mut u8, n);
        *err.add(n) = 0;
    }
}

// PCM16 LE -> f32 scratch. Reused across calls so a 20 ms push allocates nothing once warm.
thread_local! {
    static PCM: RefCell<Vec<f32>> = const { RefCell::new(Vec::new()) };
}

/// Converts `n_bytes` of mono PCM16 little-endian audio to f32 in `[-1, 1]` inside the thread-local
/// scratch buffer and returns how many samples it holds. `Err` carries the bridge reason: an odd
/// byte count (half a sample) or a null pointer with bytes.
fn pcm16_to_f32(pcm: *const u8, n_bytes: usize) -> Result<usize, String> {
    if n_bytes % 2 != 0 {
        return Err(format!("pcm16 buffer has an odd byte count ({n_bytes}); 2 bytes per sample expected"));
    }
    if pcm.is_null() {
        return if n_bytes == 0 {
            Ok(0)
        } else {
            Err("pcm16 pointer is null with a non-zero length".to_string())
        };
    }
    let bytes = unsafe { std::slice::from_raw_parts(pcm, n_bytes) };
    PCM.with(|cell| {
        let mut buf = cell.borrow_mut();
        buf.clear();
        buf.reserve(n_bytes / 2);
        let mut i = 0;
        while i + 1 < bytes.len() {
            let s = i16::from_le_bytes([bytes[i], bytes[i + 1]]);
            buf.push(s as f32 / 32768.0);
            i += 2;
        }
        Ok(buf.len())
    })
}

/// Checks the sample rate every audio entry point requires.
fn check_rate(sample_rate: u32) -> Result<(), String> {
    if sample_rate == SAMPLE_RATE {
        Ok(())
    } else {
        Err(format!(
            "unsupported sample rate {sample_rate} Hz: TinyASR needs mono {SAMPLE_RATE} Hz PCM16"
        ))
    }
}

/// Rejects a `lang` that is not exactly one code. Upstream says the same thing in longer words; the
/// bridge says it before touching the model so the reason is always the bridge's own wording.
fn check_one_lang(lang: Option<&str>) -> Result<&str, String> {
    let Some(lang) = lang else {
        return Err("no language given: TinyASR recognizes in exactly one language".to_string());
    };
    let trimmed = lang.trim();
    if trimmed.is_empty() {
        return Err("no language given: TinyASR recognizes in exactly one language".to_string());
    }
    if trimmed.contains([',', ';', ' ', '|', '+']) {
        return Err(format!(
            "several languages given (\"{trimmed}\"): TinyASR recognizes in exactly one; run tinylid first"
        ));
    }
    Ok(trimmed)
}

/// `(BRIDGE_ABI << 16) | tinyasr_version()`. Dart checks the low 16 bits are 10 (the `tinyasr.h`
/// API/model version the packs in `assets/tinyasr/` were built for) and the high 16 bits are the
/// bridge ABI it was written against.
#[no_mangle]
pub extern "C" fn gerald_tinyasr_abi_version() -> u32 {
    (BRIDGE_ABI << 16) | unsafe { raw::tinyasr_version() }
}

/// Loads a `.tzf` recognizer and `silero_vad.onnx` (both uncompressed). `NULL` on failure with the
/// reason in `err` and in `gerald_tinyasr_last_error`. The handle is freed with
/// [`gerald_tinyasr_models_free`] after every session made from it is gone.
///
/// # Safety
/// `asr_path` / `vad_path` are NUL-terminated UTF-8 or null; `err` is null or has `err_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn gerald_tinyasr_models_load(
    asr_path: *const c_char,
    vad_path: *const c_char,
    err: *mut c_char,
    err_len: usize,
) -> *mut c_void {
    clear_last_error();
    let asr = unsafe { arg_str(asr_path) }.unwrap_or("");
    let vad = unsafe { arg_str(vad_path) }.unwrap_or("");
    if asr.trim().is_empty() {
        unsafe { put_err("no recognizer model (.tzf) path given", err, err_len) };
        return std::ptr::null_mut();
    }
    if vad.trim().is_empty() {
        unsafe { put_err("no VAD model (silero_vad.onnx) path given", err, err_len) };
        return std::ptr::null_mut();
    }
    let mut upstream_err = [0 as c_char; ERR_BUF];
    let models = unsafe {
        raw::tinyasr_load_file(
            asr_path,
            vad_path,
            upstream_err.as_mut_ptr(),
            ERR_BUF,
        )
    };
    if models.is_null() {
        let why = unsafe { take_err(upstream_err.as_mut_ptr(), ERR_BUF) };
        let why = if why.is_empty() { "tinyasr_load_file failed".to_string() } else { why };
        unsafe { put_err(&why, err, err_len) };
    }
    models
}

/// Binds the optional `tinypar` paragraph model (`.tpar`, uncompressed). 1 on success, 0 on failure
/// (`err` / `gerald_tinyasr_last_error` say why). Pass an empty path to disable paragraphing.
/// Not called in v1 streaming (the `replace` event is unwired), but part of the stable ABI.
///
/// # Safety
/// `models` came from [`gerald_tinyasr_models_load`]; `para_path` is NUL-terminated or null; `err`
/// is null or has `err_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn gerald_tinyasr_models_set_para(
    models: *mut c_void,
    para_path: *const c_char,
    err: *mut c_char,
    err_len: usize,
) -> i32 {
    clear_last_error();
    if models.is_null() {
        unsafe { put_err("models handle is null", err, err_len) };
        return 0;
    }
    let mut upstream_err = [0 as c_char; ERR_BUF];
    let ok = unsafe {
        raw::tinyasr_set_para_file(models, para_path, upstream_err.as_mut_ptr(), ERR_BUF)
    };
    if ok == 0 {
        let why = unsafe { take_err(upstream_err.as_mut_ptr(), ERR_BUF) };
        let why = if why.is_empty() { "tinyasr_set_para_file failed".to_string() } else { why };
        unsafe { put_err(&why, err, err_len) };
    }
    1
}

/// How many languages the recognizer model has (0 for a null handle).
///
/// # Safety
/// `models` is null or came from [`gerald_tinyasr_models_load`].
#[no_mangle]
pub unsafe extern "C" fn gerald_tinyasr_lang_count(models: *const c_void) -> u32 {
    unsafe { raw::tinyasr_lang_count(models) }
}

/// Streaming chunk of the recognizer in ms (0 for a null handle).
///
/// # Safety
/// `models` is null or came from [`gerald_tinyasr_models_load`].
#[no_mangle]
pub unsafe extern "C" fn gerald_tinyasr_chunk_ms(models: *const c_void) -> u32 {
    unsafe { raw::tinyasr_chunk_ms(models) }
}

/// Writes the model's language codes as a JSON array of strings (`["en","es","it","pt"]`) into
/// `out` (`out_len` bytes), NUL-terminated. Returns the number of bytes written (not counting the
/// NUL), or `-1` when `out` is too small / null (then `out_len` is left untouched and
/// `gerald_tinyasr_last_error` says how many bytes were needed). A null `models` writes `[]`.
///
/// # Safety
/// `models` is null or a live handle; `out` is null or has `out_len` writable bytes.
#[no_mangle]
pub unsafe extern "C" fn gerald_tinyasr_langs_json(
    models: *const c_void,
    out: *mut c_char,
    out_len: usize,
) -> i32 {
    clear_last_error();
    let mut json = String::from("[");
    if !models.is_null() {
        let count = unsafe { raw::tinyasr_lang_count(models) };
        for i in 0..count {
            let code = unsafe { raw::tinyasr_lang(models, i) };
            if code.is_null() {
                continue;
            }
            let code = unsafe { CStr::from_ptr(code) }.to_str().unwrap_or("");
            if code.is_empty() {
                continue;
            }
            if json.len() > 1 {
                json.push(',');
            }
            json.push('"');
            for c in code.chars() {
                match c {
                    '"' => json.push_str("\\\""),
                    '\\' => json.push_str("\\\\"),
                    c if (c as u32) < 0x20 => json.push_str(&format!("\\u{:04x}", c as u32)),
                    c => json.push(c),
                }
            }
            json.push('"');
        }
    }
    json.push(']');
    let bytes = json.as_bytes();
    if out.is_null() || out_len <= bytes.len() {
        set_last_error(&format!(
            "langs_json buffer too small: {} bytes needed, {} given",
            bytes.len() + 1,
            out_len
        ));
        return -1;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), out as *mut u8, bytes.len());
        *out.add(bytes.len()) = 0;
    }
    bytes.len() as i32
}

/// Frees models loaded by [`gerald_tinyasr_models_load`]. Every session made from them must be
/// freed first (upstream's rule). A null handle is a no-op.
///
/// # Safety
/// `models` is null or came from [`gerald_tinyasr_models_load`] and was not freed yet.
#[no_mangle]
pub unsafe extern "C" fn gerald_tinyasr_models_free(models: *mut c_void) {
    if !models.is_null() {
        unsafe { raw::tinyasr_free(models) };
    }
}

/// Creates a live streaming session in exactly one language (`lang`, e.g. `"en"`). `beam` 0 = upstream
/// default (4), 1 = greedy/fastest; `low_cpu` non-zero saves CPU. `clock` is always null: upstream
/// then estimates re-decode time instead of reading a monotonic clock. `NULL` on failure, with the
/// reason in `err` and `gerald_tinyasr_last_error` (a language list, an empty language, or a
/// language this model lacks are all errors — run tinylid first to choose one).
///
/// # Safety
/// `models` came from [`gerald_tinyasr_models_load`] and outlives the session; `lang` is
/// NUL-terminated UTF-8 or null; `err` is null or has `err_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn gerald_tinyasr_session_new(
    models: *const c_void,
    lang: *const c_char,
    beam: u32,
    low_cpu: i32,
    err: *mut c_char,
    err_len: usize,
) -> *mut c_void {
    clear_last_error();
    if models.is_null() {
        unsafe { put_err("models handle is null", err, err_len) };
        return std::ptr::null_mut();
    }
    let lang_arg = unsafe { arg_str(lang) };
    if let Err(why) = check_one_lang(lang_arg) {
        unsafe { put_err(&why, err, err_len) };
        return std::ptr::null_mut();
    }
    let mut upstream_err = [0 as c_char; ERR_BUF];
    let session = unsafe {
        raw::tinyasr_session_new(
            models,
            lang,
            std::ptr::null(),
            beam,
            low_cpu,
            upstream_err.as_mut_ptr(),
            ERR_BUF,
        )
    };
    if session.is_null() {
        let why = unsafe { take_err(upstream_err.as_mut_ptr(), ERR_BUF) };
        let why = if why.is_empty() { "tinyasr_session_new failed".to_string() } else { why };
        unsafe { put_err(&why, err, err_len) };
    }
    session
}

/// Pushes mono 16 kHz PCM16 LE audio into the session and returns an **owned** copy of the JSON
/// event array (`commit` / `replace` / `partial` / `eou`; may be `[]`), or `NULL` when there is
/// nothing to report or the call was invalid (`gerald_tinyasr_last_error` then says why; a null
/// session is a plain `NULL` with no error, matching upstream). Free the result with
/// [`gerald_tinyasr_free_string`]. The audio is copied and converted to f32 here, so the caller's
/// buffer is never retained.
///
/// # Safety
/// `session` came from [`gerald_tinyasr_session_new`]; `pcm16_le` is null or points to `n_bytes`
/// readable bytes.
#[no_mangle]
pub unsafe extern "C" fn gerald_tinyasr_session_push_pcm16(
    session: *mut c_void,
    pcm16_le: *const u8,
    n_bytes: usize,
    sample_rate: u32,
) -> *mut c_char {
    clear_last_error();
    if session.is_null() {
        return std::ptr::null_mut();
    }
    if let Err(why) = check_rate(sample_rate) {
        set_last_error(&why);
        return std::ptr::null_mut();
    }
    let n = match pcm16_to_f32(pcm16_le, n_bytes) {
        Ok(n) => n,
        Err(why) => {
            set_last_error(&why);
            return std::ptr::null_mut();
        }
    };
    if n == 0 {
        return std::ptr::null_mut();
    }
    let ptr = PCM.with(|cell| {
        let buf = cell.borrow();
        let p = buf.as_ptr();
        // SAFETY: buf is not mutated until this call returns; upstream copies what it needs.
        let json = unsafe { raw::tinyasr_session_push(session, p, buf.len()) };
        // Read before the borrow ends.
        if json.is_null() {
            std::ptr::null_mut()
        } else {
            let s = unsafe { CStr::from_ptr(json) }.to_str().unwrap_or("");
            owned_cstring(s)
        }
    });
    ptr
}

/// Ends the audio: returns an **owned** copy of the final JSON event array (everything still open
/// is committed). Freed with [`gerald_tinyasr_free_string`]. `NULL` for a null session or a failed
/// call (`gerald_tinyasr_last_error`).
///
/// # Safety
/// `session` came from [`gerald_tinyasr_session_new`].
#[no_mangle]
pub unsafe extern "C" fn gerald_tinyasr_session_finish(session: *mut c_void) -> *mut c_char {
    clear_last_error();
    if session.is_null() {
        set_last_error("session handle is null");
        return std::ptr::null_mut();
    }
    let json = unsafe { raw::tinyasr_session_finish(session) };
    if json.is_null() {
        set_last_error("tinyasr_session_finish returned no events");
        return std::ptr::null_mut();
    }
    unsafe { own_upstream_json(json) }
}

/// The session's language code (the model's own spelling, e.g. `"en"`), as an **owned** string, or
/// `NULL` for a null session. Freed with [`gerald_tinyasr_free_string`].
///
/// # Safety
/// `session` came from [`gerald_tinyasr_session_new`].
#[no_mangle]
pub unsafe extern "C" fn gerald_tinyasr_session_lang(session: *const c_void) -> *mut c_char {
    clear_last_error();
    if session.is_null() {
        return std::ptr::null_mut();
    }
    let l = unsafe { raw::tinyasr_session_lang(session) };
    unsafe { own_upstream_json(l) }
}

/// Frees a session created by [`gerald_tinyasr_session_new`]. A null handle is a no-op.
///
/// # Safety
/// `session` is null or came from [`gerald_tinyasr_session_new`] and was not freed yet.
#[no_mangle]
pub unsafe extern "C" fn gerald_tinyasr_session_free(session: *mut c_void) {
    if !session.is_null() {
        unsafe { raw::tinyasr_session_free(session) };
    }
}

/// Loads the tinylid spoken-language model (`tinylid.bin`) and, when `vad_path` is non-empty, the
/// same `silero_vad.onnx` TinyASR uses, so detection hears speech only. Returns a handle freed with
/// [`gerald_tinylid_free`], or `NULL` with the reason in `err` / `gerald_tinyasr_last_error`.
/// `vad_path` may be null or empty: detection then also hears music and noise.
///
/// # Safety
/// `lid_path` / `vad_path` are NUL-terminated UTF-8 or null; `err` is null or has `err_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn gerald_tinylid_load(
    lid_path: *const c_char,
    vad_path: *const c_char,
    err: *mut c_char,
    err_len: usize,
) -> *mut c_void {
    clear_last_error();
    let lid_path = unsafe { arg_str(lid_path) }.unwrap_or("");
    if lid_path.trim().is_empty() {
        unsafe { put_err("no tinylid model (tinylid.bin) path given", err, err_len) };
        return std::ptr::null_mut();
    }
    let bytes = match std::fs::read(lid_path) {
        Ok(b) => b,
        Err(e) => {
            let why = format!("tinylid model cannot be read ({lid_path}): {e}");
            unsafe { put_err(&why, err, err_len) };
            return std::ptr::null_mut();
        }
    };
    let lid = unsafe { raw::tinylid_load(bytes.as_ptr(), bytes.len()) };
    if lid.is_null() {
        let why = format!("not a tinylid model file: {lid_path}");
        unsafe { put_err(&why, err, err_len) };
        return std::ptr::null_mut();
    }
    let vad_path = unsafe { arg_str(vad_path) }.unwrap_or("");
    if !vad_path.trim().is_empty() {
        match std::fs::read(vad_path) {
            Ok(vad) => {
                let rc = unsafe { raw::tinylid_set_vad(lid, vad.as_ptr(), vad.len()) };
                if rc != 0 {
                    // VAD is an accuracy aid, not a requirement: keep the model and say so.
                    set_last_error(&format!("tinylid_set_vad rejected {vad_path}; detecting on raw audio"));
                }
            }
            Err(e) => {
                set_last_error(&format!("VAD model cannot be read ({vad_path}): {e}; detecting on raw audio"));
            }
        }
    }
    lid
}

/// Detects which of `candidates` (comma-separated codes, e.g. `"en,es,it,pt"`) is spoken in the
/// mono 16 kHz PCM16 LE audio. Writes the chosen code into `lang_out` (`lang_len` bytes, 32 is
/// plenty) and its probability into `p_out` when non-null. Returns 1 when a language was found
/// (`lang_out` filled and NUL-terminated), 0 when there was no speech or no candidate the model
/// knows (`lang_out` set to ""), or -1 on invalid arguments (`gerald_tinyasr_last_error` says
/// which: bad sample rate, odd byte count, null model/audio/lang_out, buffer too small).
///
/// # Safety
/// `lid` came from [`gerald_tinylid_load`]; `pcm16_le` is null or points to `n_bytes` readable
/// bytes; `candidates` is null or NUL-terminated; `lang_out` has `lang_len` writable bytes;
/// `p_out` is null or writable.
#[no_mangle]
pub unsafe extern "C" fn gerald_tinylid_detect_pcm16(
    lid: *const c_void,
    pcm16_le: *const u8,
    n_bytes: usize,
    sample_rate: u32,
    candidates: *const c_char,
    lang_out: *mut c_char,
    lang_len: usize,
    p_out: *mut f32,
) -> i32 {
    clear_last_error();
    if lid.is_null() {
        set_last_error("tinylid handle is null");
        return -1;
    }
    if lang_out.is_null() || lang_len == 0 {
        set_last_error("lang_out buffer is null or empty");
        return -1;
    }
    unsafe { *lang_out = 0 };
    if let Err(why) = check_rate(sample_rate) {
        set_last_error(&why);
        return -1;
    }
    let n = match pcm16_to_f32(pcm16_le, n_bytes) {
        Ok(n) => n,
        Err(why) => {
            set_last_error(&why);
            return -1;
        }
    };
    if n == 0 {
        set_last_error("no audio to detect a language on");
        return -1;
    }
    let rc = PCM.with(|cell| {
        let buf = cell.borrow();
        // SAFETY: buf is alive for the duration of the upstream call, which copies what it keeps.
        unsafe {
            raw::tinylid_detect(
                lid,
                buf.as_ptr(),
                buf.len(),
                candidates,
                lang_out,
                lang_len,
                p_out,
            )
        }
    });
    if rc < 0 {
        set_last_error("tinylid_detect failed (null audio/model, bad candidates, or lang_out too small)");
    }
    rc
}

/// Frees a tinylid handle loaded by [`gerald_tinylid_load`]. A null handle is a no-op.
///
/// # Safety
/// `lid` is null or came from [`gerald_tinylid_load`] and was not freed yet.
#[no_mangle]
pub unsafe extern "C" fn gerald_tinylid_free(lid: *mut c_void) {
    if !lid.is_null() {
        unsafe { raw::tinylid_free(lid) };
    }
}

/// Frees a string this bridge returned (`session_push_pcm16`, `session_finish`, `session_lang`,
/// `langs_json` output is caller-owned memory and must NOT be passed here). Passing `NULL` is a
/// no-op. Every other free is invalid: upstream's pointers are owned by their object.
///
/// # Safety
/// `p` is null or a pointer returned by this bridge and not freed yet.
#[no_mangle]
pub unsafe extern "C" fn gerald_tinyasr_free_string(p: *mut c_char) {
    if !p.is_null() {
        unsafe { drop(CString::from_raw(p)) };
    }
}

/// Sets the process-global last bridge error (for tests / Dart-side bookkeeping). The string is
/// copied, `msg` may be null (clears the error).
///
/// # Safety
/// `msg` is null or a NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn gerald_tinyasr_set_last_error(msg: *const c_char) {
    match unsafe { arg_str(msg) } {
        Some(s) if !s.is_empty() => set_last_error(s),
        _ => clear_last_error(),
    }
}

/// The last bridge-level failure as a NUL-terminated string in static-lifetime-per-call memory, or
/// `NULL` when the last call did not fail. The pointer stays valid until the next bridge call that
/// sets or clears it, so copy it immediately (Dart's `Utf8` view does). Never freed.
#[no_mangle]
pub extern "C" fn gerald_tinyasr_last_error() -> *const c_char {
    match LAST_ERROR.lock() {
        Ok(slot) => slot.as_ref().map_or(std::ptr::null(), |c| c.as_ptr()),
        Err(_) => std::ptr::null(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn abi_version_packs_bridge_and_upstream() {
        let v = gerald_tinyasr_abi_version();
        assert_eq!(v >> 16, BRIDGE_ABI);
        assert_eq!(v & 0xFFFF, 10);
    }

    #[test]
    fn one_language_is_enforced() {
        assert_eq!(check_one_lang(Some(" en ")), Ok("en"));
        assert!(check_one_lang(None).is_err());
        assert!(check_one_lang(Some("")).is_err());
        assert!(check_one_lang(Some("en,es")).is_err());
        assert!(check_one_lang(Some("en es")).is_err());
    }

    #[test]
    fn pcm16_converts_to_unit_range() {
        let bytes = [0x00u8, 0x00, 0x00, 0x40, 0x00, 0xC0]; // 0, +16384, -16384
        let n = pcm16_to_f32(bytes.as_ptr(), bytes.len()).unwrap();
        assert_eq!(n, 3);
        PCM.with(|cell| {
            let buf = cell.borrow();
            assert_eq!(buf[0], 0.0);
            assert_eq!(buf[1], 0.5);
            assert_eq!(buf[2], -0.5);
        });
        assert!(pcm16_to_f32(bytes.as_ptr(), 3).is_err());
        assert!(pcm16_to_f32(std::ptr::null(), 2).is_err());
        assert_eq!(pcm16_to_f32(std::ptr::null(), 0).unwrap(), 0);
    }

    #[test]
    fn only_16k_is_accepted() {
        assert!(check_rate(16_000).is_ok());
        assert!(check_rate(48_000).is_err());
        assert!(check_rate(8_000).is_err());
    }

    #[test]
    fn errors_round_trip_through_last_error() {
        clear_last_error();
        assert!(gerald_tinyasr_last_error().is_null());
        set_last_error("boom");
        let p = gerald_tinyasr_last_error();
        assert!(!p.is_null());
        assert_eq!(unsafe { CStr::from_ptr(p) }.to_str().unwrap(), "boom");
        clear_last_error();
        assert!(gerald_tinyasr_last_error().is_null());
    }

    #[test]
    fn null_handles_do_not_crash() {
        let mut err = [0 as c_char; 64];
        // All of these must be safe no-ops / errors, never a crash.
        assert_eq!(unsafe { gerald_tinyasr_lang_count(std::ptr::null()) }, 0);
        assert_eq!(unsafe { gerald_tinyasr_chunk_ms(std::ptr::null()) }, 0);
        assert!(unsafe { gerald_tinyasr_session_new(std::ptr::null(), b"en\0".as_ptr() as *const c_char, 0, 0, err.as_mut_ptr(), 64) }.is_null());
        assert!(unsafe { gerald_tinyasr_session_push_pcm16(std::ptr::null_mut(), std::ptr::null(), 0, 16_000) }.is_null());
        assert!(unsafe { gerald_tinyasr_session_finish(std::ptr::null_mut()) }.is_null());
        assert!(unsafe { gerald_tinyasr_session_lang(std::ptr::null()) }.is_null());
        assert!(unsafe { gerald_tinylid_detect_pcm16(std::ptr::null(), std::ptr::null(), 0, 16_000, std::ptr::null(), std::ptr::null_mut(), 0, std::ptr::null_mut()) } < 0);
        unsafe { gerald_tinyasr_models_free(std::ptr::null_mut()) };
        unsafe { gerald_tinyasr_session_free(std::ptr::null_mut()) };
        unsafe { gerald_tinylid_free(std::ptr::null_mut()) };
        unsafe { gerald_tinyasr_free_string(std::ptr::null_mut()) };
        unsafe { gerald_tinyasr_set_last_error(std::ptr::null()) };
        assert!(gerald_tinyasr_last_error().is_null());
    }

    #[test]
    fn owned_strings_round_trip_and_free() {
        let p = owned_cstring("{\"type\":\"commit\"}");
        assert!(!p.is_null());
        assert_eq!(unsafe { CStr::from_ptr(p) }.to_str().unwrap(), "{\"type\":\"commit\"}");
        unsafe { gerald_tinyasr_free_string(p) };
        assert!(owned_cstring("bad\0string").is_null());
    }
}
