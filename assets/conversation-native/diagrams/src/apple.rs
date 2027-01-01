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
    unsafe {
        hc_render_diagram_with_style(kind, source, length, ptr::null(), 0, output_length, success)
    }
}

/// # Safety
/// The source and style are readable for their respective lengths. The two out
/// parameters are writable and do not alias either input. Release the returned
/// buffer with hc_free_diagram. An empty style selects the classic renderer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_render_diagram_with_style(
    kind: u32,
    source: *const u8,
    length: usize,
    style: *const u8,
    style_length: usize,
    output_length: *mut usize,
    success: *mut bool,
) -> *mut u8 {
    if (source.is_null() && length != 0)
        || (style.is_null() && style_length != 0)
        || output_length.is_null()
        || success.is_null()
    {
        return ptr::null_mut();
    }
    let result = catch_unwind(|| {
        if length > 1024 * 1024 {
            return Err("Diagram exceeds 1 MB".to_owned());
        }
        if style_length > 1024 * 1024 {
            return Err("Drawing style exceeds 1 MB".to_owned());
        }
        let bytes = if length == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(source, length) }
        };
        let input = str::from_utf8(bytes).map_err(|e| e.to_string())?;
        let drawing_style = if style_length == 0 {
            super::DrawingStyle::default()
        } else {
            let bytes = unsafe { slice::from_raw_parts(style, style_length) };
            super::parse_style(str::from_utf8(bytes).map_err(|e| e.to_string())?)?
        };
        match kind {
            1 => super::mermaid_with_style(input, &drawing_style).map(String::into_bytes),
            2 => super::graphviz_with_style(input, &drawing_style),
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
/// Pass only the pointer and length returned by either render function, once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_free_diagram(data: *mut u8, length: usize) {
    if !data.is_null() {
        unsafe { drop(Box::from_raw(ptr::slice_from_raw_parts_mut(data, length))) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn render(kind: u32, source: &[u8], style: &[u8]) -> (bool, String) {
        let mut length = 0;
        let mut success = false;
        unsafe {
            let output = hc_render_diagram_with_style(
                kind,
                source.as_ptr(),
                source.len(),
                style.as_ptr(),
                style.len(),
                &mut length,
                &mut success,
            );
            assert!(!output.is_null());
            let text = String::from_utf8(slice::from_raw_parts(output, length).to_vec()).unwrap();
            hc_free_diagram(output, length);
            (success, text)
        }
    }

    #[test]
    fn classic_keeps_the_original_abi_output() {
        for (kind, source) in [(1, "flowchart LR; A --> B"), (2, "digraph { A -> B }")] {
            let expected = match kind {
                1 => super::super::mermaid(source).unwrap(),
                _ => String::from_utf8(super::super::graphviz(source).unwrap()).unwrap(),
            };
            let mut length = 0;
            let mut success = false;
            unsafe {
                let output = hc_render_diagram(
                    kind,
                    source.as_ptr(),
                    source.len(),
                    &mut length,
                    &mut success,
                );
                assert!(success);
                assert_eq!(slice::from_raw_parts(output, length), expected.as_bytes());
                hc_free_diagram(output, length);
            }
            for style in [b"".as_slice(), b"\"classic\"", b"{}"] {
                assert_eq!(
                    render(kind, source.as_bytes(), style),
                    (true, expected.clone())
                );
            }
        }
    }

    #[test]
    fn styles_cross_the_bridge_for_both_renderers() {
        for (kind, source) in [(1, "flowchart LR; A --> B"), (2, "digraph { A -> B }")] {
            let sketch = render(kind, source.as_bytes(), b"\"sketch\"");
            assert!(sketch.0, "{}", sketch.1);
            assert!(sketch.1.contains("Gallery Ink") && sketch.1.contains("@font-face"));
            assert_eq!(sketch, render(kind, source.as_bytes(), b"\"sketch\""));
            let custom = render(
                kind,
                source.as_bytes(),
                br##"{"ink":"#123456","strokeWidth":3}"##,
            );
            assert!(custom.0, "{}", custom.1);
            assert!(custom.1.contains("#123456"));
        }
    }

    #[test]
    fn invalid_style_and_input_return_owned_errors() {
        for style in [b"{".as_slice(), b"\xff", b"\"unknown\""] {
            let (success, error) = render(1, b"flowchart LR; A --> B", style);
            assert!(!success);
            assert!(!error.is_empty());
        }
        assert!(!render(1, b"\xff", b"{}").0);
        assert!(!render(3, b"flowchart LR; A --> B", b"{}").0);
        assert_eq!(
            render(1, &vec![b'a'; 1024 * 1024 + 1], b"{}").1,
            "Diagram exceeds 1 MB"
        );
        assert_eq!(
            render(1, b"flowchart LR; A --> B", &vec![b'a'; 1024 * 1024 + 1]).1,
            "Drawing style exceeds 1 MB"
        );
    }

    #[test]
    fn null_nonempty_style_is_rejected_without_writing_outputs() {
        let mut length = 19;
        let mut success = true;
        unsafe {
            assert!(
                hc_render_diagram_with_style(
                    1,
                    ptr::null(),
                    0,
                    ptr::null(),
                    1,
                    &mut length,
                    &mut success,
                )
                .is_null()
            );
        }
        assert_eq!(length, 19);
        assert!(success);
    }
}
