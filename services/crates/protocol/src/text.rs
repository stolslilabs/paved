//! A message's text as game-core's `chat.ts` reads it (`social.md` 5.2, `services.md` 6): its normal form, its length in
//! code points, and the word filter applied to a served list. The service runs them on the World's texts; a reader's
//! client runs the filter on an encrypted message after opening it. `services/fixtures/social-rules.json`'s `world`
//! section holds game-core's answers, replayed by the social service's tests.

use crate::text_tables::{FOLD, WORD};

/// What the filter puts in place of a listed word (game-core's `CHAT_FILTER_MASK`).
pub const FILTER_MASK: &str = "•••";

/// JavaScript's `\s` (and what `trim` drops): Rust's `char::is_whitespace` differs by U+0085 and U+FEFF.
pub fn js_space(c: char) -> bool {
    c == '\u{feff}' || (c != '\u{85}' && c.is_whitespace())
}

/// The characters `normal_message` drops: the control characters but tab, line feed and carriage return, the zero-width
/// ones and the direction marks and overrides.
fn dropped(c: char) -> bool {
    matches!(c, '\u{0}'..='\u{8}' | '\u{b}' | '\u{c}' | '\u{e}'..='\u{1f}' | '\u{7f}' | '\u{200b}'..='\u{200f}'
        | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
}

/// A message as it is kept (game-core's `normalMessage`): those characters dropped, each run of white space one space,
/// trimmed.
pub fn normal_message(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut space = false;
    for c in text.chars().filter(|c| !dropped(*c)) {
        if js_space(c) {
            space = true;
            continue;
        }
        if space && !out.is_empty() {
            out.push(' ');
        }
        space = false;
        out.push(c);
    }
    out
}

/// The length the limits count: code points, so an emoji is one (game-core's `chatLength`).
pub fn chat_length(text: &str) -> usize {
    text.chars().count()
}

/// A letter or a digit (`\p{L}` or `\p{N}`): a listed word is masked only where neither precedes nor follows it.
fn word_char(c: char) -> bool {
    let c = u32::from(c);
    let at = WORD.partition_point(|(_, hi)| *hi < c);
    WORD.get(at).is_some_and(|(lo, _)| *lo <= c)
}

/// A character as the case-insensitive match compares it: the least of the code points JavaScript's `/iu` takes as
/// equal (its simple case folding: `ſ` is `s`, `ς` is `σ`, `ı` is only itself).
fn fold(c: char) -> char {
    let at = FOLD.binary_search_by_key(&u32::from(c), |(from, _)| *from);
    at.ok().and_then(|at| char::from_u32(FOLD[at].1)).unwrap_or(c)
}

/// The text with each listed word, whatever its case and as a whole word ("class" is not "ass"), put as `FILTER_MASK`;
/// the longest listed word first (game-core's `filterWords`).
pub fn filter_words(text: &str, words: &[String]) -> String {
    let mut listed: Vec<Vec<char>> = words
        .iter()
        .map(|w| w.trim_matches(js_space))
        .filter(|w| !w.is_empty())
        .map(|w| w.chars().map(fold).collect())
        .collect();
    if listed.is_empty() {
        return text.to_owned();
    }
    // By length in UTF-16 units, as JavaScript sorts them (stable).
    listed.sort_by_key(|w| std::cmp::Reverse(w.iter().map(|c| c.len_utf16()).sum::<usize>()));
    let chars: Vec<char> = text.chars().collect();
    let mut out = String::with_capacity(text.len());
    let mut i = 0;
    while i < chars.len() {
        let starts = i == 0 || !word_char(chars[i - 1]);
        let found = listed.iter().find(|w| {
            let end = i + w.len();
            starts
                && chars
                    .get(i..end)
                    .is_some_and(|s| s.iter().map(|c| fold(*c)).eq(w.iter().copied()))
                && chars.get(end).is_none_or(|c| !word_char(*c))
        });
        match found {
            Some(w) => {
                out.push_str(FILTER_MASK);
                i += w.len();
            }
            None => {
                out.push(chars[i]);
                i += 1;
            }
        }
    }
    out
}
