//! Native smoke harness for the built bridge DLL.
//!
//! It loads `gerald_tinyasr_bridge.dll` at run time (what `dart:ffi` does), calls the bridge ABI,
//! prints every JSON event and asserts the run produced at least one `commit`. It deliberately does
//! **not** link the bridge lib: the `[lib]` is a `cdylib` only, and this example must prove the
//! DLL itself resolves and works, not an in-process copy of the same symbols.
//!
//! ```text
//! cargo build --release
//! cargo run --release --example smoke -- <dll> <model-dir> <audio.raw> [lang|candidates]
//! ```
//!
//! `<model-dir>` holds the **uncompressed** `en-es-it-pt.tzf`, `silero_vad.onnx` and `tinylid.bin`
//! (the extracted `%LOCALAPPDATA%\Gerald\tinyasr\tinyasr-10-en-es-it-pt-v1\` cache, or unzip
//! `assets/tinyasr/*.gz` yourself). `<audio.raw>` is mono 16 kHz PCM16 little-endian, no header.
//! `<lang>` is one code (`en`) or a comma-separated candidate list (`en,es,it,pt`) to run `tinylid`
//! first, exactly as the Dart client's `auto` mode does.

#![allow(non_snake_case)]

use std::env;
use std::ffi::{c_char, c_void, CStr, CString};
use std::path::Path;

#[cfg(windows)]
#[link(name = "kernel32")]
extern "system" {
    fn LoadLibraryA(name: *const c_char) -> *mut c_void;
    fn GetProcAddress(module: *mut c_void, name: *const c_char) -> *mut c_void;
}

fn sym(module: *mut c_void, name: &str) -> *mut c_void {
    let c = CString::new(name).unwrap();
    let p = unsafe { GetProcAddress(module, c.as_ptr()) };
    assert!(!p.is_null(), "missing export {name}");
    p
}

fn load(dll: &str) -> *mut c_void {
    let c = CString::new(dll).unwrap();
    let m = unsafe { LoadLibraryA(c.as_ptr()) };
    assert!(!m.is_null(), "LoadLibraryA failed for {dll}");
    m
}

type AbiVersion = unsafe extern "C" fn() -> u32;
type ModelsLoad = unsafe extern "C" fn(*const c_char, *const c_char, *mut c_char, usize) -> *mut c_void;
type ModelsFree = unsafe extern "C" fn(*mut c_void);
type LangsJson = unsafe extern "C" fn(*const c_void, *mut c_char, usize) -> i32;
type SessionNew = unsafe extern "C" fn(*const c_void, *const c_char, u32, i32, *mut c_char, usize) -> *mut c_void;
type SessionPush = unsafe extern "C" fn(*mut c_void, *const u8, usize, u32) -> *mut c_char;
type SessionFinish = unsafe extern "C" fn(*mut c_void) -> *mut c_char;
type SessionFree = unsafe extern "C" fn(*mut c_void);
type FreeString = unsafe extern "C" fn(*mut c_char);
type LidLoad = unsafe extern "C" fn(*const c_char, *const c_char, *mut c_char, usize) -> *mut c_void;
type LidDetect = unsafe extern "C" fn(*const c_void, *const u8, usize, u32, *const c_char, *mut c_char, usize, *mut f32) -> i32;
type LidFree = unsafe extern "C" fn(*mut c_void);
type LastError = unsafe extern "C" fn() -> *const c_char;

struct Bridge {
    _lib: *mut c_void,
    abi: AbiVersion,
    models_load: ModelsLoad,
    models_free: ModelsFree,
    langs_json: LangsJson,
    session_new: SessionNew,
    session_push: SessionPush,
    session_finish: SessionFinish,
    session_free: SessionFree,
    free_string: FreeString,
    lid_load: LidLoad,
    lid_detect: LidDetect,
    lid_free: LidFree,
    last_error: LastError,
}

fn bridge(dll: &str) -> Bridge {
    let lib = load(dll);
    Bridge {
        abi: unsafe { std::mem::transmute(sym(lib, "gerald_tinyasr_abi_version")) },
        models_load: unsafe { std::mem::transmute(sym(lib, "gerald_tinyasr_models_load")) },
        models_free: unsafe { std::mem::transmute(sym(lib, "gerald_tinyasr_models_free")) },
        langs_json: unsafe { std::mem::transmute(sym(lib, "gerald_tinyasr_langs_json")) },
        session_new: unsafe { std::mem::transmute(sym(lib, "gerald_tinyasr_session_new")) },
        session_push: unsafe { std::mem::transmute(sym(lib, "gerald_tinyasr_session_push_pcm16")) },
        session_finish: unsafe { std::mem::transmute(sym(lib, "gerald_tinyasr_session_finish")) },
        session_free: unsafe { std::mem::transmute(sym(lib, "gerald_tinyasr_session_free")) },
        free_string: unsafe { std::mem::transmute(sym(lib, "gerald_tinyasr_free_string")) },
        lid_load: unsafe { std::mem::transmute(sym(lib, "gerald_tinylid_load")) },
        lid_detect: unsafe { std::mem::transmute(sym(lib, "gerald_tinylid_detect_pcm16")) },
        lid_free: unsafe { std::mem::transmute(sym(lib, "gerald_tinylid_free")) },
        last_error: unsafe { std::mem::transmute(sym(lib, "gerald_tinyasr_last_error")) },
        _lib: lib,
    }
}

fn cstr(s: &str) -> CString {
    CString::new(s).unwrap()
}

fn read_c(buf: &[c_char]) -> String {
    let b: Vec<u8> = buf.iter().take_while(|c| **c != 0).map(|c| *c as u8).collect();
    String::from_utf8_lossy(&b).into_owned()
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.len() < 3 {
        eprintln!("usage: smoke <dll> <model-dir> <audio.raw> [lang|candidates]");
        std::process::exit(2);
    }
    let dll_path = &args[0];
    let dir = Path::new(&args[1]);
    let audio = &args[2];
    let lang_arg = args.get(3).cloned().unwrap_or_else(|| "en".to_string());

    let b = bridge(dll_path);
    let version = unsafe { (b.abi)() };
    println!("abi version: {version:#x} (bridge {}, tinyasr {})", version >> 16, version & 0xFFFF);
    assert_eq!(version & 0xFFFF, 10, "unexpected tinyasr_version in the ABI word");

    let mut err = [0 as c_char; 512];
    let asr = cstr(&dir.join("en-es-it-pt.tzf").to_string_lossy());
    let vad = cstr(&dir.join("silero_vad.onnx").to_string_lossy());
    let models = unsafe { (b.models_load)(asr.as_ptr(), vad.as_ptr(), err.as_mut_ptr(), err.len()) };
    if models.is_null() {
        eprintln!("models_load failed: {} | last_error: {}", read_c(&err), unsafe {
            CStr::from_ptr((b.last_error)()).to_string_lossy()
        });
        std::process::exit(1);
    }

    let mut langs_buf = [0 as c_char; 512];
    let n = unsafe { (b.langs_json)(models, langs_buf.as_mut_ptr(), langs_buf.len()) };
    println!("langs_json: {n} -> {}", read_c(&langs_buf));

    let raw = std::fs::read(audio).expect("read audio file");
    assert!(raw.len() % 2 == 0, "raw PCM16 file has an odd byte count");
    println!("audio: {} bytes ({:.2} s)", raw.len(), raw.len() as f32 / 32000.0);

    // Auto language mode: tinylid over the whole clip, restricted to the pack's candidates.
    let lang = if lang_arg.contains(',') {
        let lid = unsafe {
            (b.lid_load)(
                cstr(&dir.join("tinylid.bin").to_string_lossy()).as_ptr(),
                vad.as_ptr(),
                err.as_mut_ptr(),
                err.len(),
            )
        };
        assert!(!lid.is_null(), "tinylid_load failed: {}", read_c(&err));
        let mut out = [0 as c_char; 32];
        let mut p = 0.0f32;
        let rc = unsafe {
            (b.lid_detect)(
                lid,
                raw.as_ptr(),
                raw.len(),
                16_000,
                cstr(&lang_arg).as_ptr(),
                out.as_mut_ptr(),
                out.len(),
                &mut p,
            )
        };
        let code = read_c(&out);
        println!("tinylid: rc={rc} lang={code} p={p:.3}");
        unsafe { (b.lid_free)(lid) };
        if rc == 1 { code } else { "en".to_string() }
    } else {
        lang_arg
    };
    println!("recognizing in: {lang}");

    let session = unsafe {
        (b.session_new)(models, cstr(&lang).as_ptr(), 0, 0, err.as_mut_ptr(), err.len())
    };
    if session.is_null() {
        eprintln!("session_new failed: {} | last_error: {}", read_c(&err), unsafe {
            CStr::from_ptr((b.last_error)()).to_string_lossy()
        });
        std::process::exit(1);
    }

    let mut commits = 0usize;
    let mut eous = 0usize;
    for chunk in raw.chunks(3200) {
        // 100 ms at 16 kHz, the same granularity the Dart client pushes.
        let bytes = if chunk.len() == 3200 { &chunk[..] } else { chunk };
        let ptr = unsafe { (b.session_push)(session, bytes.as_ptr(), bytes.len(), 16_000) };
        if !ptr.is_null() {
            let s = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
            unsafe { (b.free_string)(ptr) };
            if s != "[]" {
                println!("push: {s}");
                commits += s.matches("\"type\":\"commit\"").count();
                eous += s.matches("\"type\":\"eou\"").count();
            }
        }
    }
    let ptr = unsafe { (b.session_finish)(session) };
    if !ptr.is_null() {
        let s = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
        unsafe { (b.free_string)(ptr) };
        println!("finish: {s}");
        commits += s.matches("\"type\":\"commit\"").count();
        eous += s.matches("\"type\":\"eou\"").count();
    }

    // A non-16 kHz push must be rejected (NULL + a reason), never crash.
    let bad = unsafe { (b.session_push)(session, [0u8; 200].as_ptr(), 200, 48_000) };
    assert!(bad.is_null(), "48 kHz push was not rejected");
    let last = unsafe { (b.last_error)() };
    let last = if last.is_null() {
        String::new()
    } else {
        unsafe { CStr::from_ptr(last) }.to_string_lossy().into_owned()
    };
    println!("bad-rate last_error: {last}");

    unsafe { (b.session_free)(session) };
    unsafe { (b.models_free)(models) };

    println!("commits={commits} eous={eous}");
    if commits == 0 {
        eprintln!("FAIL: no commit event");
        std::process::exit(1);
    }
    println!("OK");
}
