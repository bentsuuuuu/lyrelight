use std::ffi::{c_char, c_int, c_void, CString};

const UBRK_WORD: c_int = 1;
const UBRK_DONE: c_int = -1;

type UBrkOpenFn = unsafe extern "C" fn(
    brk_type: c_int,
    locale: *const c_char,
    text: *const u16,
    text_length: c_int,
    status: *mut c_int,
) -> *mut c_void;
type UBrkFirstFn = unsafe extern "C" fn(bi: *mut c_void) -> c_int;
type UBrkNextFn = unsafe extern "C" fn(bi: *mut c_void) -> c_int;
type UBrkGetRuleStatusFn = unsafe extern "C" fn(bi: *mut c_void) -> c_int;
type UBrkCloseFn = unsafe extern "C" fn(bi: *mut c_void);

/// Dynamically loaded handle to the system ICU4C library (`libicuuc` on Linux, `libicucore` on macOS).
pub struct SystemIcu4c {
    _handle: *mut c_void,
    pub library_name: String,
    ubrk_open: UBrkOpenFn,
    ubrk_first: UBrkFirstFn,
    ubrk_next: UBrkNextFn,
    ubrk_get_rule_status: UBrkGetRuleStatusFn,
    ubrk_close: UBrkCloseFn,
}

// The resolved C function pointers are process-global and thread-safe to invoke with per-call iterators.
unsafe impl Send for SystemIcu4c {}
unsafe impl Sync for SystemIcu4c {}

impl SystemIcu4c {
    pub fn load() -> Option<Self> {
        let candidates: &[(&str, &[&str])] = if cfg!(target_os = "macos") {
            &[("/usr/lib/libicucore.A.dylib", &[""])]
        } else {
            &[
                ("libicuuc.so.74", &["_74", ""]),
                ("libicuuc.so.76", &["_76", ""]),
                ("libicuuc.so.75", &["_75", ""]),
                ("libicuuc.so.72", &["_72", ""]),
                ("libicuuc.so.70", &["_70", ""]),
                ("libicuuc.so", &["", "_74", "_76", "_75", "_72", "_70"]),
            ]
        };

        for (lib_name, suffixes) in candidates {
            let c_lib = CString::new(*lib_name).ok()?;
            let handle = unsafe { libc::dlopen(c_lib.as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL) };
            if handle.is_null() {
                continue;
            }
            for suffix in *suffixes {
                if let Some(loaded) = unsafe { Self::resolve_symbols(handle, lib_name, suffix) } {
                    return Some(loaded);
                }
            }
            unsafe { libc::dlclose(handle) };
        }
        None
    }

    unsafe fn resolve_symbols(
        handle: *mut c_void,
        lib_name: &str,
        suffix: &str,
    ) -> Option<Self> {
        let open = load_sym(handle, &format!("ubrk_open{suffix}"))?;
        let first = load_sym(handle, &format!("ubrk_first{suffix}"))?;
        let next = load_sym(handle, &format!("ubrk_next{suffix}"))?;
        let status = load_sym(handle, &format!("ubrk_getRuleStatus{suffix}"))?;
        let close = load_sym(handle, &format!("ubrk_close{suffix}"))?;

        Some(Self {
            _handle: handle,
            library_name: format!("{lib_name} (suffix={:?})", suffix),
            ubrk_open: std::mem::transmute::<*mut c_void, UBrkOpenFn>(open),
            ubrk_first: std::mem::transmute::<*mut c_void, UBrkFirstFn>(first),
            ubrk_next: std::mem::transmute::<*mut c_void, UBrkNextFn>(next),
            ubrk_get_rule_status: std::mem::transmute::<*mut c_void, UBrkGetRuleStatusFn>(status),
            ubrk_close: std::mem::transmute::<*mut c_void, UBrkCloseFn>(close),
        })
    }

    /// Segment UTF-8 text using ICU4C `UBRK_WORD` with locale `"th"`.
    /// Returns `(byte_start, byte_end, is_word_like)` ranges covering the entire string.
    pub fn segment_word_th(&self, text: &str) -> Vec<(usize, usize, bool)> {
        if text.is_empty() {
            return Vec::new();
        }

        // Build UTF-16 buffer and map each UTF-16 code-unit index -> UTF-8 byte offset.
        let mut utf16 = Vec::with_capacity(text.len());
        let mut u16_to_u8 = Vec::with_capacity(text.len() + 1);
        for (byte_idx, ch) in text.char_indices() {
            let mut buf = [0u16; 2];
            let encoded = ch.encode_utf16(&mut buf);
            for unit in encoded {
                u16_to_u8.push(byte_idx);
                utf16.push(*unit);
            }
        }
        u16_to_u8.push(text.len());

        let locale = CString::new("th").expect("static locale");
        let mut err: c_int = 0;

        let iter = unsafe {
            (self.ubrk_open)(
                UBRK_WORD,
                locale.as_ptr(),
                utf16.as_ptr(),
                utf16.len() as c_int,
                &mut err,
            )
        };
        if iter.is_null() || err > 0 {
            return vec![(0, text.len(), true)];
        }

        let mut out = Vec::new();
        unsafe {
            let mut prev = (self.ubrk_first)(iter);
            loop {
                let next = (self.ubrk_next)(iter);
                if next == UBRK_DONE {
                    break;
                }
                let rule_status = (self.ubrk_get_rule_status)(iter);
                // In ICU4C UWordBreak: UBRK_WORD_NONE = 0, UBRK_WORD_NONE_LIMIT = 100.
                // Word-like tokens (numbers, letters, kana, ideographs/Thai) have status >= 100.
                let is_word_like = rule_status >= 100;
                let b_start = u16_to_u8[prev as usize];
                let b_end = u16_to_u8[next as usize];
                if b_end > b_start {
                    out.push((b_start, b_end, is_word_like));
                }
                prev = next;
            }
            (self.ubrk_close)(iter);
        }

        out
    }
}

unsafe fn load_sym(handle: *mut c_void, name: &str) -> Option<*mut c_void> {
    let c_name = CString::new(name).ok()?;
    let ptr = libc::dlsym(handle, c_name.as_ptr());
    if ptr.is_null() {
        None
    } else {
        Some(ptr)
    }
}
