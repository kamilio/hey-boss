use std::{panic::catch_unwind, ptr, slice, str};

/// # Safety
/// The source is readable for length bytes. The two out parameters are writable
/// and do not alias the input. Release the returned buffer with hc_free_diagram.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_render_diagram(
    kind: u32,
    source: *const u8,
    length: usize,
    output_length: *mut usize,
    success: *mut bool,
) -> *mut u8 {
    if (source.is_null() && length != 0) || output_length.is_null() || success.is_null() {
        return ptr::null_mut();
    }
    let result = catch_unwind(|| {
        if length > 1024 * 1024 {
            return Err("Diagram exceeds 1 MB".to_owned());
        }
        let bytes = if length == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(source, length) }
        };
        let input = str::from_utf8(bytes).map_err(|e| e.to_string())?;
        match kind {
            1 => super::mermaid(input).map(String::into_bytes),
            2 => super::graphviz(input),
            _ => Err("Unknown diagram kind".to_owned()),
        }
    })
    .unwrap_or_else(|_| Err("Diagram rendering failed".to_owned()));
    let ok = result.is_ok();
    let buffer = result.unwrap_or_else(String::into_bytes).into_boxed_slice();
    unsafe {
        *success = ok;
        *output_length = buffer.len();
    }
    Box::into_raw(buffer).cast()
}

/// # Safety
/// Pass only the pointer and length returned by hc_render_diagram, once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_free_diagram(data: *mut u8, length: usize) {
    if !data.is_null() {
        unsafe { drop(Box::from_raw(ptr::slice_from_raw_parts_mut(data, length))) }
    }
}
