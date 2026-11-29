use std::{ffi::c_void, ptr::NonNull, sync::OnceLock};

#[link(name = "icucore")]
unsafe extern "C" {
    fn ucol_openRules(
        rules: *const u16,
        length: i32,
        normalization: i32,
        strength: i32,
        parse_error: *mut c_void,
        status: *mut i32,
    ) -> *mut c_void;
    fn ucol_setAttribute(collator: *mut c_void, attribute: i32, value: i32, status: *mut i32);
    fn ucol_setMaxVariable(collator: *mut c_void, group: i32, status: *mut i32);
    fn ucol_strcoll(
        collator: *const c_void,
        left: *const u16,
        left_length: i32,
        right: *const u16,
        right_length: i32,
    ) -> i32;
    fn ucol_getSortKey(
        collator: *const c_void,
        text: *const u16,
        length: i32,
        result: *mut u8,
        capacity: i32,
    ) -> i32;
    fn ucol_close(collator: *mut c_void);
}

struct Collation {
    raw: NonNull<c_void>,
    ignored: [bool; 128],
    ascii_primary: [u8; 128],
}

// ICU permits concurrent read-only use of a collator. Configuration finishes
// before OnceLock publishes this handle; subsequent calls only compare strings or generate sort keys.
unsafe impl Send for Collation {}
unsafe impl Sync for Collation {}

impl Drop for Collation {
    fn drop(&mut self) {
        unsafe { ucol_close(self.raw.as_ptr()) }
    }
}

impl Collation {
    fn new() -> std::result::Result<Self, String> {
        let rules: Vec<u16> = include_str!("../data/root-search.rules")
            .encode_utf16()
            .collect();
        let mut status = 0;
        // UCOL_ON=17, UCOL_PRIMARY=0. Use the upstream root search rules: Apple's
        // locale search tailoring adds distinctions absent from T3's Intl search.
        let raw = unsafe {
            ucol_openRules(
                rules.as_ptr(),
                rules.len() as i32,
                17,
                0,
                std::ptr::null_mut(),
                &mut status,
            )
        };
        let raw = NonNull::new(raw)
            .ok_or_else(|| format!("Project search collation failed ({status})"))?;
        let mut result = Self {
            raw,
            ignored: [false; 128],
            ascii_primary: [0; 128],
        };
        unsafe {
            // Alternate=shifted, normalization=on, case level/first/numeric=off.
            // ICU constants: alternate=1, caseFirst=2, caseLevel=3,
            // normalization=4, numeric=7; OFF=16, ON=17, SHIFTED=20.
            for (attribute, value) in [(1, 20), (4, 17), (3, 16), (2, 16), (7, 16)] {
                ucol_setAttribute(raw.as_ptr(), attribute, value, &mut status);
            }
            // UCOL_REORDER_CODE_PUNCTUATION: ignore spaces/punctuation, not symbols.
            ucol_setMaxVariable(raw.as_ptr(), 0x1001, &mut status);
        }
        if status > 0 {
            return Err(format!("Project search collation failed ({status})"));
        }
        result.ignored = std::array::from_fn(|i| result.equal(&[i as u16], &[]));
        result.ascii_primary = std::array::from_fn(|i| {
            if (i as u8).is_ascii_alphanumeric() {
                result.first_primary(&[i as u16])
            } else {
                0
            }
        });
        Ok(result)
    }

    fn equal(&self, left: &[u16], right: &[u16]) -> bool {
        // Query-sized windows are bounded to 512 UTF-16 units.
        unsafe {
            ucol_strcoll(
                self.raw.as_ptr(),
                left.as_ptr(),
                left.len() as i32,
                right.as_ptr(),
                right.len() as i32,
            ) == 0
        }
    }

    fn first_primary(&self, units: &[u16]) -> u8 {
        // ICU only guarantees usable output when the complete sort key fits.
        let length = unsafe {
            ucol_getSortKey(
                self.raw.as_ptr(),
                units.as_ptr(),
                units.len() as i32,
                std::ptr::null_mut(),
                0,
            )
        };
        let mut key = vec![0; length as usize];
        unsafe {
            ucol_getSortKey(
                self.raw.as_ptr(),
                units.as_ptr(),
                units.len() as i32,
                key.as_mut_ptr(),
                length,
            );
        }
        key[0]
    }

    fn significant(&self, unit: u16) -> bool {
        unit >= 128 || !self.ignored[unit as usize]
    }
}

static COLLATION: OnceLock<std::result::Result<Collation, String>> = OnceLock::new();

pub(crate) struct ProjectQuery {
    units: Vec<u16>,
    ascii: bool,
    filtered: Vec<u16>,
    first: u8,
    scratch: Vec<u16>,
    collation: Option<&'static Collation>,
}

fn lower(unit: u16) -> u16 {
    if (65..=90).contains(&unit) {
        unit + 32
    } else {
        unit
    }
}

fn alphanumeric(unit: u16) -> bool {
    unit < 128 && (unit as u8).is_ascii_alphanumeric()
}

impl ProjectQuery {
    pub(crate) fn new(text: &str) -> crate::Result<Self> {
        let bounded: String = text.trim().chars().take(256).collect();
        let units: Vec<u16> = bounded.encode_utf16().collect();
        let mut query = Self {
            units,
            ascii: bounded.is_ascii(),
            filtered: Vec::new(),
            first: 0,
            scratch: Vec::new(),
            collation: None,
        };
        // Ordinary unfiltered sidebar pages never initialize ICU.
        if query.units.is_empty() {
            return Ok(query);
        }
        let collation = COLLATION
            .get_or_init(Collation::new)
            .as_ref()
            .map_err(|message| message.clone())?;
        query.filtered = query
            .units
            .iter()
            .copied()
            .filter(|&c| collation.significant(c))
            .map(lower)
            .collect();
        query.first = collation.first_primary(&query.units);
        query.collation = Some(collation);
        Ok(query)
    }

    pub(crate) fn contains(&mut self, text: &str) -> bool {
        let Some(collation) = self.collation else {
            return true;
        };
        // T3 compares windows of the query's UTF-16 length. Whole-string folding
        // would change expansions, combining marks, and deleted punctuation.
        if self.ascii && text.is_ascii() {
            return text.as_bytes().windows(self.units.len()).any(|window| {
                window
                    .iter()
                    .copied()
                    .filter(|&c| !collation.ignored[c as usize])
                    .map(|c| lower(c as u16))
                    .eq(self.filtered.iter().copied())
            });
        }
        self.scratch.clear();
        self.scratch.extend(text.encode_utf16());
        self.scratch.windows(self.units.len()).any(|window| {
            Self::matches_window(
                collation,
                window,
                &self.units,
                self.ascii,
                &self.filtered,
                self.first,
            )
        })
    }

    fn matches_window(
        collation: &Collation,
        window: &[u16],
        units: &[u16],
        ascii: bool,
        filtered: &[u16],
        first: u8,
    ) -> bool {
        let Some(candidate) = window.iter().copied().find(|&c| collation.significant(c)) else {
            // An entirely ignored ASCII window has the empty primary key.
            return first == 0;
        };
        // Fixed root search rules have no ASCII-led contraction that changes
        // the first primary weight. This also rejects CJK queries in ASCII rows
        // while preserving accented letters and expansions such as AE / Æ-.
        if alphanumeric(candidate) && collation.ascii_primary[candidate as usize] != first {
            return false;
        }
        if ascii && window.iter().all(|&c| c < 128) {
            return window
                .iter()
                .copied()
                .filter(|&c| collation.significant(c))
                .map(lower)
                .eq(filtered.iter().copied());
        }
        collation.equal(window, units)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_reference_search_equivalences_without_changing_window_length() {
        for (label, text, expected) in [
            ("Łódź", "lodz", true),
            ("Ａlpha", "alpha", true),
            ("カフェ", "カフエ", true),
            ("ガ", "カ", true),
            ("Ё", "Е", true),
            ("नमस्ते", "नमसत", false),
            ("أ", "ا", true),
            ("ة", "ه", true),
            ("ؤ", "و", true),
            ("ى", "ي", true),
            ("ᄀ", "ᆨ", true),
            ("ㄲ", "ᄁ", false),
            ("＝", "≠", false),
            ("Alpha-Beta", "alpha beta", true),
            ("Alpha-Beta", "alphabeta", false),
            ("Straße", "strasse", false),
            ("ß", "s", false),
            ("e\u{301}", "e", true),
            ("AE", "Æ-", true),
            ("OE", "œ-", true),
            ("ss", "ß-", true),
            ("Café", "cafe", true),
            ("İ", "i", true),
            ("cost$", "cost+", false),
            ("a", "--", false),
            ("-", ".", true),
            ("😀", "😁", false),
        ] {
            assert_eq!(
                ProjectQuery::new(text).unwrap().contains(label),
                expected,
                "{label:?}/{text:?}"
            );
        }
        let empty = ProjectQuery::new("  ").unwrap();
        assert!(empty.collation.is_none());
        assert_eq!(
            ProjectQuery::new(&"😀".repeat(300)).unwrap().units.len(),
            512
        );
    }

    #[test]
    fn ascii_shortcut_preserves_native_collation_classes() {
        let query = ProjectQuery::new("a").unwrap();
        let c = query.collation.unwrap();
        let mut pairs: Vec<[u16; 2]> = (0..128)
            .flat_map(|a| (0..128).map(move |b| [a, b]))
            .collect();
        let key = |pair: &[u16]| {
            pair.iter()
                .copied()
                .filter(|&x| c.significant(x))
                .map(lower)
                .collect::<Vec<_>>()
        };
        // Check both directions: no conflated classes, and no split classes.
        for pair in &pairs {
            assert!(c.equal(pair, &key(pair)), "{pair:?}");
        }
        pairs.sort_by(|a, b| unsafe {
            ucol_strcoll(c.raw.as_ptr(), a.as_ptr(), 2, b.as_ptr(), 2).cmp(&0)
        });
        for adjacent in pairs.windows(2) {
            assert_eq!(
                c.equal(&adjacent[0], &adjacent[1]),
                key(&adjacent[0]) == key(&adjacent[1])
            );
        }
    }

    #[test]
    fn ascii_primary_prefix_survives_every_bmp_suffix() {
        let query = ProjectQuery::new("a").unwrap();
        let c = query.collation.unwrap();
        for unit in (0..128u16).filter(|&unit| alphanumeric(unit)) {
            for suffix in 0..=u16::MAX {
                assert_eq!(
                    c.first_primary(&[unit, suffix]),
                    c.ascii_primary[unit as usize],
                    "ASCII-led primary changed: {unit:x} {suffix:x}"
                );
            }
        }
    }

    #[test]
    fn optimized_windows_agree_with_native_unicode_comparison() {
        let atoms = [
            "A", "a", "B", "q", "0", "1", " ", "-", "$", "+", "\0", "\t", "Ł", "ó", "Ａ", "ガ",
            "カ", "ェ", "エ", "Ё", "Е", "न", "स्", "ते", "é", "e\u{301}", "ß", "ss", "ﬀ", "ff", "😀",
            "\u{301}", "\u{034f}", "\u{200d}", "\u{fe0f}", "أ", "ا", "ᄀ", "ᆨ", "ㄲ", "ᄁ", "＝",
            "≠",
        ];
        let mut random = 0x49ab2cd3u64;
        let mut next = || {
            random ^= random << 13;
            random ^= random >> 7;
            random ^= random << 17;
            random
        };
        for iteration in 0..10_000 {
            let label: String = (0..next() % 12 + 2)
                .map(|_| atoms[next() as usize % atoms.len()])
                .collect();
            let text: String = if iteration % 3 == 0 {
                let characters: Vec<char> = label.chars().collect();
                let start = next() as usize % characters.len();
                let length = next() as usize % (characters.len() - start) + 1;
                characters[start..start + length].iter().collect()
            } else {
                (0..next() % 5 + 1)
                    .map(|_| atoms[next() as usize % atoms.len()])
                    .collect()
            };
            let mut query = ProjectQuery::new(&text).unwrap();
            let Some(c) = query.collation else {
                continue;
            };
            let units: Vec<u16> = label.encode_utf16().collect();
            for window in units.windows(query.units.len()) {
                assert_eq!(
                    ProjectQuery::matches_window(
                        c,
                        window,
                        &query.units,
                        query.ascii,
                        &query.filtered,
                        query.first
                    ),
                    c.equal(window, &query.units),
                    "{window:?}/{:?}",
                    query.units
                );
            }
            assert_eq!(
                query.contains(&label),
                units
                    .windows(query.units.len())
                    .any(|w| c.equal(w, &query.units))
            );
        }
    }
}
