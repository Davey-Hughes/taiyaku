//! Natural ordering for page names, chapter names and titles.

use std::cmp::Ordering;

/// One token of a name: a run of digits read as a number, or anything else.
#[derive(Debug, PartialEq)]
enum Token {
    Number(f64),
    Text(String),
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum NumberMode {
    Decimal,
    DigitRuns,
}

fn tokenize(name: &str, numbers: NumberMode) -> Vec<Token> {
    let chars: Vec<char> = name.chars().collect();
    let mut tokens = Vec::new();
    let mut i = 0;
    while i < chars.len() {
        let start = i;
        if chars[i].is_ascii_digit() {
            while i < chars.len() && chars[i].is_ascii_digit() {
                i += 1;
            }
            // A decimal point counts only when digits follow it.
            if numbers == NumberMode::Decimal
                && i + 1 < chars.len()
                && chars[i] == '.'
                && chars[i + 1].is_ascii_digit()
            {
                i += 1;
                while i < chars.len() && chars[i].is_ascii_digit() {
                    i += 1;
                }
            }
            let text: String = chars[start..i].iter().collect();
            tokens.push(Token::Number(text.parse().unwrap_or(f64::MAX)));
        } else {
            while i < chars.len() && !chars[i].is_ascii_digit() {
                i += 1;
            }
            tokens.push(Token::Text(
                chars[start..i].iter().collect::<String>().to_lowercase(),
            ));
        }
    }
    tokens
}

/// The volume number in a directory's name.
///
/// Takes the first digit run immediately preceded — optionally across one space
/// — by `v`, `vol`, `vol.` or `第`, and falls back to the first digit run when
/// none of those appear. Leading zeros are stripped, so `v007`, `v7` and `第7巻`
/// group together.
///
/// The marker is searched for before the fallback is used because a number
/// appearing *before* the volume marker — `[2015] ONE PIECE v077` — would
/// otherwise be read from its first digit run (2015) rather than the volume
/// the name actually carries (77). A year in trailing parentheses, `ONE PIECE
/// v077 (2015)`, does not test this: `077` is already the first digit run
/// there, so the marker scan and a bare first-digit-run rule agree on it
/// regardless of which one runs.
///
/// **The scanner does not call this one.** Its `builtin-volume` rule calls
/// [`volume_number_marked`] below, because the fallback above is wrong for a
/// rule applied to every filename in a library: `Kaguya-sama - c001.cbz` has
/// no volume marker, and answering `1` for it gives every chapter file a
/// volume it does not have. This function keeps the fallback because both of
/// its callers — `inventory::group_by_volume`, and `taiyaku-cli`'s
/// `the_inventory_finds_every_duplicate_set` corpus check, which walks the
/// same `op-duplicates` directories — are handed something that *is* a
/// volume by construction, so a bare `069` is a volume number there.
///
/// Deliberately not a regex. This is hand-written and carries a guard a regex
/// in a text box will not, since a year *before* the marker
/// (`[2015] ONE PIECE v077`) must not be read as the volume. Re-expressing it
/// as a default regex would be a second implementation of this behaviour, and
/// it would drift.
#[must_use]
pub fn volume_number(name: &str) -> Option<u32> {
    const MARKERS: [&str; 4] = ["vol.", "vol", "v", "第"];

    let chars: Vec<char> = name.chars().collect();
    let mut fallback = None;
    let mut at = 0;
    while at < chars.len() {
        if !chars[at].is_ascii_digit() {
            at += 1;
            continue;
        }
        let start = at;
        while at < chars.len() && chars[at].is_ascii_digit() {
            at += 1;
        }
        let number: Option<u32> = chars[start..at].iter().collect::<String>().parse().ok();
        if fallback.is_none() {
            fallback = number;
        }
        let before = chars[..start].iter().collect::<String>().to_lowercase();
        let before = before.strip_suffix(' ').unwrap_or(&before);
        if MARKERS.iter().any(|marker| before.ends_with(marker)) {
            return number;
        }
    }
    fallback
}

/// A marker that introduces a number, and the suffix that must follow the
/// digits for it to count.
///
/// **`after` exists for `第` alone, and it is not optional decoration.** `第`
/// is an ordinal prefix, not a unit: `第69巻` is volume 69 and `第7話` is
/// chapter 7, and the counter that disambiguates them — `巻` for volumes,
/// `話` or `章` for chapters — comes *after* the digits. With `第` in both
/// marker sets and nothing looking past the number, every Japanese-named file
/// under the seeded defaults would take a volume number and a chapter number
/// with the same value.
///
/// A bare `第7` with no counter is genuinely ambiguous and answers neither. A
/// layout that writes one is served by a `regex` rule, which is what the rule
/// layer's escape hatch is for.
struct Marker {
    before: &'static str,
    after: Option<&'static str>,
}

/// Volume markers. Unlike a regex alternation, the order here decides
/// nothing: [`marked_number`] checks every marker with `.any()` and returns
/// the same number whichever one matches, so there is no "longest match
/// wins" to preserve by ordering `vol.` before `vol`.
const VOLUME_MARKERS: [Marker; 4] = [
    Marker {
        before: "vol.",
        after: None,
    },
    Marker {
        before: "vol",
        after: None,
    },
    Marker {
        before: "v",
        after: None,
    },
    Marker {
        before: "第",
        after: Some("巻"),
    },
];

/// Chapter markers. `c` and `ch` are short enough to need the word-boundary
/// test in [`marked_number`]; see its doc. `話` and `章` both count chapters.
///
/// **`話` and `巻` are measured** in the development corpus; see
/// the project notes' kanji counter survey. `章` is included on knowledge of
/// the language rather than measurement — it appears zero times there. `回`
/// and `卷` are deliberately absent for the same reason: also measured at
/// zero, and adding either is a two-line change once a corpus shows one. `章`
/// stays despite scoring the same zero, because it can only ever fire on an
/// explicit `第N章` — it cannot produce a false positive the way a wrong
/// marker could — and dropping a correct Japanese counter to match one
/// corpus would be overfitting in the other direction.
const CHAPTER_MARKERS: [Marker; 9] = [
    Marker {
        before: "chapter",
        after: None,
    },
    Marker {
        before: "chp.",
        after: None,
    },
    Marker {
        before: "chp",
        after: None,
    },
    Marker {
        before: "ch.",
        after: None,
    },
    Marker {
        before: "ch",
        after: None,
    },
    Marker {
        before: "c.",
        after: None,
    },
    Marker {
        before: "c",
        after: None,
    },
    Marker {
        before: "第",
        after: Some("話"),
    },
    Marker {
        before: "第",
        after: Some("章"),
    },
];

/// The first digit run introduced by one of `markers`, with an optional
/// decimal part, and **no fallback**.
///
/// The scan every marked reader in this module shares, each with its own
/// marker set, rather than carrying a second copy.
///
/// **A marker must start a word.** `c` and `v` are one character, so without
/// this they match the tail of ordinary words: `Scan by ABC 2019` reads as
/// 2019 because `abc` ends in `c`, and `Series Nov 7` reads as 7 because
/// `nov` ends in `v`.
///
/// ASCII-only, because every kanji is alphanumeric to Unicode and
/// `単行本第7話` has to keep working.
///
/// `f64` because both callers want one: `member.chapter_declared` is `REAL`
/// for half-chapters, and `work.volume` is `REAL` because — in that column's
/// own words — "omnibus and half-volumes exist".
fn marked_number(name: &str, markers: &[Marker]) -> Option<f64> {
    let chars: Vec<char> = name.chars().collect();
    marked_at(&chars, markers, 0).map(|(number, _)| number)
}

/// The number starting at `chars[start]`, if a digit is there, and the index
/// just past it.
fn number_at(chars: &[char], start: usize) -> Option<(f64, usize)> {
    if !chars.get(start).is_some_and(char::is_ascii_digit) {
        return None;
    }
    let mut at = start;
    while at < chars.len() && chars[at].is_ascii_digit() {
        at += 1;
    }
    // One decimal part, and only when a digit follows the point — so
    // `c001.cbz` reads as 1 rather than tripping over the extension.
    if chars.get(at) == Some(&'.') && chars.get(at + 1).is_some_and(char::is_ascii_digit) {
        at += 1;
        while at < chars.len() && chars[at].is_ascii_digit() {
            at += 1;
        }
    }
    let number: f64 = chars[start..at].iter().collect::<String>().parse().ok()?;
    Some((number, at))
}

/// [`marked_number`]'s scan from `chars[from]`, answering also the index
/// just past the number, where a range's `-` starts.
fn marked_at(chars: &[char], markers: &[Marker], from: usize) -> Option<(f64, usize)> {
    let mut at = from;
    while at < chars.len() {
        let Some((number, end)) = number_at(chars, at) else {
            at += 1;
            continue;
        };
        let start = at;
        at = end;
        let before = chars[..start].iter().collect::<String>().to_lowercase();
        let before = before.strip_suffix([' ', '.']).unwrap_or(&before);
        // `strip_suffix` rather than `ends_with`, because the head it hands
        // back is exactly what the word-boundary test needs: the character
        // before the marker, or nothing at all.
        if markers.iter().any(|marker| {
            before.strip_suffix(marker.before).is_some_and(|head| {
                head.chars()
                    .next_back()
                    .is_none_or(|c| !c.is_ascii_alphanumeric())
            }) && marker.after.is_none_or(|counter| {
                // Compared directly against `chars[at..]` rather than
                // collected into a `String` first — that string would be
                // the rest of the name, built on every digit run this scan
                // finds regardless of whether any marker even has an
                // `after` to check, which is most of them: those entries
                // are `None` and never look at it.
                let mut tail = chars[at..].iter().copied();
                counter.chars().all(|c| tail.next() == Some(c))
            })
        }) {
            return Some((number, at));
        }
    }
    None
}

/// The volume number in a name, **only where a marker says so**, or an
/// EPUB's or a PDF's `leading_number` where no marker does.
///
/// [`volume_number`] falls back to the first bare digit run when no marker
/// appears, which is right for `inventory` — it is handed a directory that is a
/// volume by construction. It is wrong for the scanner's `builtin-volume` rule,
/// which is applied to every filename in a library: with the fallback,
/// `Kaguya-sama - c001.cbz` comes back as volume 1, and every chapter file in
/// the corpus acquires a volume number it does not have.
///
/// The marker scan is `chapter_number`'s over another marker set; see
/// [`marked_number`].
///
/// Any other layout whose volumes carry no marker is served by a `regex`
/// rule, which is what the rule layer's escape hatch is for.
#[must_use]
pub fn volume_number_marked(name: &str) -> Option<f64> {
    marked_number(name, &VOLUME_MARKERS).or_else(|| leading_number(name))
}

/// A book's leading number, `1 - Dungeon Crawler Carl.epub`: one to three
/// ASCII digits at the very start of a name ending `.epub` or `.pdf` in any
/// case, then exactly ` - `. It makes a directory of numbered books a series.
/// Comic archives are left out, because a comic's `01 - Chapter.cbz` numbers
/// a chapter; a PDF is read as an EPUB is, a comic's `01 - Chapter.pdf`
/// included (O897). Three digits at most, because `2001 - A Space
/// Odyssey.epub` opens on a year. A marker wins over it, since it names the
/// volume outright where this may only order a set.
fn leading_number(name: &str) -> Option<f64> {
    let (_, extension) = name.rsplit_once('.')?;
    if !(extension.eq_ignore_ascii_case("epub") || extension.eq_ignore_ascii_case("pdf")) {
        return None;
    }
    let digits = name.bytes().take_while(u8::is_ascii_digit).count();
    if !(1..=3).contains(&digits) || !name[digits..].starts_with(" - ") {
        return None;
    }
    name[..digits].parse().ok()
}

/// A range of volumes in a name, `v01-03`, as its first and last volume,
/// **only where a marker says so**; the first is [`volume_number_marked`]'s,
/// since a marker wins there. An EPUB's or a PDF's leading number reads no
/// range.
///
/// The `-` touches both numbers and the last is larger, so names that look
/// like a range keep their volume alone: `Series - v01 - 003` (a chapter),
/// `v03-01`, and `v01 (2019-2020)` (years). ASCII letters may follow, a
/// release's own suffix (`v12-13s`), and then the word must end.
pub fn volume_range_marked(name: &str) -> Option<(f64, f64)> {
    let chars: Vec<char> = name.chars().collect();
    let (first, end) = marked_at(&chars, &VOLUME_MARKERS, 0)?;
    if chars.get(end) != Some(&'-') {
        return None;
    }
    let (last, mut at) = number_at(&chars, end + 1)?;
    while chars.get(at).is_some_and(char::is_ascii_alphabetic) {
        at += 1;
    }
    if chars.get(at).is_some_and(char::is_ascii_alphanumeric) {
        return None;
    }
    (last > first).then_some((first, last))
}

/// Part markers. `pt.` is listed beside `pt` because `pt. 4` has two
/// separators and [`marked_number`] strips one, as `ch.` is for chapters.
const PART_MARKERS: [Marker; 3] = [
    Marker {
        before: "part",
        after: None,
    },
    Marker {
        before: "pt.",
        after: None,
    },
    Marker {
        before: "pt",
        after: None,
    },
];

/// The part of one volume a name marks: `part1`, `part 1`, `pt1`, `pt. 1`
/// or `(1 of 3)`, right after the volume with only separators
/// between, when the name has one. The marker may follow a `(` or `[` there,
/// whose pair closes after the number or a count [`of_parts`] allows.
///
/// A part is merged in order like a chapter, never kept as a copy of its
/// volume, so a part this misses hides its pages behind another copy. The
/// markers must start a word, as every [`marked_number`] marker does:
/// `Rampart3` ends in `part` and `Concept2` in `pt`, and neither is a part.
#[must_use]
pub fn part_number(name: &str) -> Option<f64> {
    let chars: Vec<char> = name.chars().collect();
    let Some((_, end)) = marked_at(&chars, &VOLUME_MARKERS, 0) else {
        return marked_at(&chars, &PART_MARKERS, 0)
            .map(|(part, _)| part)
            .or_else(|| part_of_parts(&chars, 0..chars.len()));
    };
    // A title can name a part of its own, before the volume (`JoJo's Bizarre
    // Adventure Part 4 - v04`) or after it (`v01 - Lantern of Tide - Part
    // 1`), and reading it would merge two releases of that volume as parts.
    // A `第N巻`'s counter ends the volume's marker.
    let end = end + usize::from(chars.get(end) == Some(&'巻'));
    let from = (end..chars.len()).find(|&at| !SEPARATORS.contains(&chars[at]))?;
    let close = match chars[from] {
        '(' => Some(')'),
        '[' => Some(']'),
        _ => None,
    };
    let marker = from + usize::from(close.is_some());
    marked_at(&chars, &PART_MARKERS, marker)
        .filter(|&(_, after)| is_marked_part(&chars[marker..after]))
        .filter(|&(part, after)| {
            close.is_none_or(|close| {
                let after = of_parts(&chars, part, after).unwrap_or(after);
                chars.get(after) == Some(&close)
            })
        })
        .map(|(part, _)| part)
        .or_else(|| part_of_parts(&chars, from..from + 1))
}

/// What a name joins its words with, which alone may stand between a
/// volume and its part's marker, or the `(` or `[` that opens
/// before the marker.
const SEPARATORS: [char; 5] = [' ', '-', '_', '.', ','];

/// Whether `chars` is a part marker, one separator at most and a number,
/// as [`marked_at`] reads one.
fn is_marked_part(chars: &[char]) -> bool {
    let lower: Vec<char> = chars.iter().flat_map(|c| c.to_lowercase()).collect();
    PART_MARKERS.iter().any(|marker| {
        let marker: Vec<char> = marker.before.chars().collect();
        lower.strip_prefix(marker.as_slice()).is_some_and(|rest| {
            let rest = rest
                .strip_prefix(&[' '])
                .or_else(|| rest.strip_prefix(&['.']))
                .unwrap_or(rest);
            number_at(rest, 0).is_some()
        })
    })
}

/// The N of the first `(N of M)` opening at one of `opens`, as [`of_parts`]
/// bounds it.
fn part_of_parts(chars: &[char], opens: std::ops::Range<usize>) -> Option<f64> {
    opens
        .filter(|&open| chars.get(open) == Some(&'('))
        .find_map(|open| {
            let (part, end) = number_at(chars, open + 1)?;
            let close = of_parts(chars, part, end)?;
            (chars.get(close) == Some(&')')).then_some(part)
        })
}

/// The index just past ` of M` (any case) at `chars[at]`, when M is at least
/// 2 and `part` at most M: `(1 of 1)` is a whole volume, and `(3 of 2)` no
/// part.
fn of_parts(chars: &[char], part: f64, at: usize) -> Option<usize> {
    let of: String = chars.get(at..at + 4)?.iter().collect();
    if !of.eq_ignore_ascii_case(" of ") {
        return None;
    }
    let (count, end) = number_at(chars, at + 4)?;
    (count >= 2.0 && part <= count).then_some(end)
}

/// The chapter number in a name.
///
/// Takes the first digit run — with an optional decimal part — immediately
/// preceded, optionally across one space or a `.`, by `c`, `ch`, `chp`,
/// `chapter` or `第`. **There is no fallback**, which deliberately differs
/// from [`volume_number`].
///
/// `volume_number` falls back to the first digit run when no marker appears,
/// and that is right for its callers: `inventory` and the corpus check
/// (`the_inventory_finds_every_duplicate_set`) hand it a directory that is a
/// volume by construction, so a bare `069` is a volume number. A chapter
/// parser with the same fallback would answer for every volume file in a
/// library — `Series - v01 (2023).cbz` would carry chapter 1 — and the
/// scanner's `builtin-chapter` rule (§4) would then set `chapter` on
/// everything it saw. A chapter number requires its marker.
///
/// `f64` rather than `u32` because `member.chapter_declared` is `REAL` and
/// half-chapters exist: `c001.5` is one file in the corpus's chapters root.
/// Leading zeros are stripped by the parse, so `c001` and `c1` agree.
///
/// `第` needs its own counter to say which number it is: `第7話` and `第12章`
/// are chapters, `第7巻` is a volume answered by [`volume_number_marked`]
/// instead, and a bare `第7` with no counter answers neither — see
/// [`Marker`]. Without that counter check, `第` would match anything after
/// it and every Japanese-named file under the seeded defaults would take a
/// volume number and a chapter number with the same value.
///
/// **The dotted forms are listed as markers rather than trimmed**, which is
/// how [`volume_number`] above already handles `vol.`: its `MARKERS` carries
/// both `"vol."` and `"vol"`. `Ch. 7` has *two* separators between the marker
/// and the digit, and the single `strip_suffix` below removes one — so `ch.`
/// has to be a marker in its own right.
///
/// **A marker must start at a word boundary, and that guard is doing real
/// work.** `c` and `ch` are one and two characters, so without it they match
/// the *tail of ordinary words*: `Scan by ABC 2019` reads as chapter 2019
/// because `abc` ends in `c`, and `which 7` reads as chapter 7 because
/// `which` ends in `ch`. This is the same hole the no-fallback rule above
/// exists to close, reached by a different route — a name with no chapter in
/// it getting a chapter number — so closing one without the other would have
/// been half a decision.
///
/// The boundary test is ASCII-only on purpose: `第7話` must keep working when
/// it follows a kanji, and `char::is_alphanumeric` would reject that, since
/// every kanji is alphanumeric to Unicode.
#[must_use]
pub fn chapter_number(name: &str) -> Option<f64> {
    marked_number(name, &CHAPTER_MARKERS)
}

/// How many chars of `name` its series `title` covers when the name begins
/// with it in any case, so a reader can start after a title that has a
/// chapter phrase of its own (O836). A char count, not a byte length: the
/// index is handed to readers that count chars.
///
/// The title is read as words, so it must end where a word of the name does:
/// `X Chapter 25` does not begin with `X Chapter 2`, and a reader started
/// inside `25` would lose the chapter 25 the whole name reads. The boundary
/// is the ASCII word rule a marker's start is held to.
#[must_use]
pub fn title_end(name: &str, title: &str) -> Option<usize> {
    let mut chars = name.chars();
    let matched = title.chars().all(|t| {
        chars
            .next()
            .is_some_and(|c| c.to_lowercase().eq(t.to_lowercase()))
    });
    let in_word = |c: Option<char>| c.is_some_and(|c| c.is_ascii_alphanumeric());
    let ends_word = !(in_word(title.chars().next_back()) && in_word(chars.next()));
    (matched && ends_word).then(|| title.chars().count())
}

/// [`chapter_number`] read from the `from`th char on, past a title that
/// [`title_end`] measured (O836). The chars before `from` stay in view, so a
/// marker still has to start a word: `Fooc5` read from 3 reads no chapter,
/// as the whole name reads none.
#[must_use]
pub fn chapter_number_from(name: &str, from: usize) -> Option<f64> {
    let chars: Vec<char> = name.chars().collect();
    marked_at(&chars, &CHAPTER_MARKERS, from).map(|(number, _)| number)
}

/// The year a file's name gives, `(2013)`, or the first of a span,
/// `(2019-2020)` with a hyphen or an en dash. Only what opens a parenthesis
/// counts, since a bare `2018–2022` or `2099` can be part of a title, and
/// only from 1900 to 2099, so a count such as `(of 04)` is none.
#[must_use]
pub fn year_in_parentheses(name: &str) -> Option<u32> {
    name.split('(').skip(1).find_map(|opened| {
        let (year, rest) = opened.split_at_checked(4)?;
        let year = year.parse().ok()?;
        (rest.starts_with([')', '-', '–']) && (1900..=2099).contains(&year)).then_some(year)
    })
}

/// Compare two names in natural order.
///
/// Fractional chapters belong after their whole-number chapter.
/// A `.digits` suffix stays with the number so `c005.cbz` sorts before
/// `c005.5.cbz`: comparing the separator `.` against the extension `.cbz`
/// would put them in the opposite order.
#[must_use]
pub fn natural_cmp(a: &str, b: &str) -> Ordering {
    compare_names(a, b, NumberMode::Decimal)
}

/// Compare titles in natural order, treating each ASCII digit run as its own number.
#[must_use]
pub fn digit_run_cmp(a: &str, b: &str) -> Ordering {
    compare_names(a, b, NumberMode::DigitRuns)
}

fn compare_names(a: &str, b: &str, numbers: NumberMode) -> Ordering {
    let (ta, tb) = (tokenize(a, numbers), tokenize(b, numbers));
    for pair in ta.iter().zip(tb.iter()) {
        let ordering = match pair {
            (Token::Number(x), Token::Number(y)) => x.partial_cmp(y).unwrap_or(Ordering::Equal),
            (Token::Text(x), Token::Text(y)) => x.cmp(y),
            // Digits before letters, so `9.jpg` precedes `cover.jpg`.
            (Token::Number(_), Token::Text(_)) => Ordering::Less,
            (Token::Text(_), Token::Number(_)) => Ordering::Greater,
        };
        if ordering != Ordering::Equal {
            return ordering;
        }
    }
    ta.len().cmp(&tb.len())
}

#[cfg(test)]
mod tests;
