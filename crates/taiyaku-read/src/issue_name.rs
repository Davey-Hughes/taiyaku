//! What a single comic issue's file name says it is: its title, its number and
//! any subtitle, as "Which files are issues" of
//! `docs/superpowers/specs/2026-12-25-comics-issues-design.md` reads them.
//!
//! One name can't settle every number: `Wolverine Origins 41` is an issue
//! beside `Wolverine Origins 005`, and `Catch 22` alone is a title. The
//! reading says what it still needs in [`Certainty`], and whoever sees the
//! directory settles it.

use std::cmp::Ordering;
use std::ops::Range;

use crate::{chapter_number, part_number, volume_range_marked};

/// An issue's number as a label shows it: `236`, `23.1`, `24A` or `-1`,
/// without leading zeros.
///
/// Ordered by value, then by letter, a plain number first. Two texts of one
/// value, `1.1` and `1.10`, are ordered by the text, so that only equal
/// numbers compare equal.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IssueNumber(String);

/// What an issue's number still needs before it is one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Certainty {
    Certain,
    /// Needs a certain issue of the same title beside it.
    BesideACertainOne,
    /// Words stand between a `vN` and the number: needs another file with the
    /// same words, which [`IssueName::title`] holds with the `vN`.
    BesideItsWords,
}

/// A title and the `vN` after it in a comic archive's name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunName {
    /// Empty where the `vN` opens the name.
    pub title: String,
    pub volume: IssueNumber,
    /// The words after the `vN`, in lower case. Empty where there are none.
    pub rest: String,
    /// Whether [`Self::rest`] tells one extra book of a run from another, as
    /// `Annual 1999` does, where a volume's subtitle tells nothing.
    pub extra: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IssueName {
    pub title: String,
    pub number: IssueNumber,
    pub subtitle: Option<String>,
    pub certainty: Certainty,
    /// A `vN` stood directly before the number: the run's, and no part of the
    /// title.
    pub run: bool,
}

impl IssueNumber {
    /// Digits with an optional minus before them and an optional fraction and
    /// one letter after, and nothing else.
    #[must_use]
    pub fn parse(text: &str) -> Option<Self> {
        let digits = text.strip_prefix('-').unwrap_or(text);
        if number_len(digits)? != digits.len() {
            return None;
        }
        let minus = &text[..text.len() - digits.len()];
        let unpadded = digits.trim_start_matches('0');
        let zero = if unpadded.starts_with(|c: char| c.is_ascii_digit()) {
            ""
        } else {
            "0"
        };
        Some(Self(format!("{minus}{zero}{unpadded}")))
    }

    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }

    /// The value and the letter after it, empty for a plain number.
    fn parts(&self) -> (f64, &str) {
        let digits = self.0.trim_end_matches(|c: char| c.is_ascii_alphabetic());
        // `parse` lets in only what a float reads.
        (digits.parse().unwrap_or(f64::MAX), &self.0[digits.len()..])
    }
}

impl Ord for IssueNumber {
    fn cmp(&self, other: &Self) -> Ordering {
        let ((a, a_letter), (b, b_letter)) = (self.parts(), other.parts());
        a.total_cmp(&b)
            .then_with(|| a_letter.cmp(b_letter))
            .then_with(|| self.0.cmp(&other.0))
    }
}

impl PartialOrd for IssueNumber {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

/// The archives an issue comes in, and the suffixes set aside inside a name.
const COMICS: [&str; 6] = ["cbz", "cbr", "cb7", "cbt", "zip", "rar"];

/// What parts a title from its number.
const SEPARATORS: [char; 3] = [' ', '-', '_'];
const SPACES: [char; 2] = [' ', '_'];

/// What a title doesn't end in: `Batman, 012` is an issue of `Batman`.
const TITLE_END: [char; 4] = [' ', '-', '_', ','];

/// What may stand between a word such as `Vol` and the number it marks.
const MARK_GAP: [char; 5] = [' ', '-', '_', '.', '#'];

/// The words that make the number after them a volume's.
const VOLUMES: [&str; 7] = ["v", "vol", "vols", "volume", "volumes", "tome", "tomes"];

/// The words that make the number after them a chapter's. [`chapter_number`]
/// reads `第3話`, but not past a `_`, a `-` or a `#`.
const CHAPTERS: [&str; 5] = ["c", "ch", "chp", "chapter", "chapters"];

/// A chapter's as well, but a title can hold an episode of its own:
/// `Doctor Who - Episode 1 - The Dead Planet 001` is an issue.
const EPISODES: [&str; 4] = ["ep", "eps", "episode", "episodes"];

/// Words that number a part of a story, unless three digits or more follow:
/// `Harley's Little Black Book 002` is an issue.
const PARTS: [&str; 6] = ["part", "parts", "pt", "book", "books", "season"];

/// Words that name a run's extra issues, so a `vN` before them is still the
/// run's.
const EXTRAS: [&str; 6] = ["annual", "annuals", "special", "specials", "giant", "size"];

/// Reads a comic archive's name, given without its reading-order number, as
/// `title [vN] number [- subtitle]`. `None` is no issue, whatever stands
/// beside it.
#[must_use]
pub fn read_issue_name(name: &str) -> Option<IssueName> {
    let stem = comic_stem(name)?;
    let (issue, hash) = read_stem(stem)?;
    if hash {
        return Some(issue);
    }
    // A volume alone in a bracket after the number makes the file that volume,
    // as in `Mob Psycho 100 (v01)`. It stands after the number where the name
    // up to it reads as the same issue.
    let volume = (asides(stem).into_iter().rev())
        .find(|aside| is_a_volume(stem[aside.clone()].trim_matches(['(', ')', '[', ']'])));
    let after_the_number = volume
        .and_then(|aside| read_stem(&stem[..aside.start]))
        .is_some_and(|(before, _)| before.title == issue.title);
    (!after_the_number).then_some(issue)
}

/// Reads the `vN` of a comic archive's name and the title before it, whether
/// or not the name reads as an issue. `None` for a chapter, a range or a part
/// of a volume, which files of one volume share.
#[must_use]
pub fn read_run_name(name: &str) -> Option<RunName> {
    let stem = comic_stem(name)?;
    let text = read_text(stem)?;
    if volume_range_marked(&text).is_some() || part_number(stem).is_some() {
        return None;
    }
    let volume = last_volume(&text)?;
    let digits = text[volume.clone()].trim_start_matches(|c: char| !c.is_ascii_digit());
    let number = &digits[..number_len(digits)?];
    let rest = text[volume.end..].to_lowercase();
    let words: Vec<_> = (rest.split(|c: char| !c.is_alphanumeric() && c != '.'))
        .filter(|word| !word.is_empty())
        .collect();
    Some(RunName {
        title: spaced(&title_before(&text, volume.start)),
        volume: IssueNumber::parse(number)?,
        rest: words.join(" "),
        extra: names_an_extra(&words),
    })
}

/// Whether `words`, those after a `vN`, end in a number or only say `Annual`
/// or the like. A year says when a volume came out too (`v4 1984`), so it
/// needs such a word before it.
fn names_an_extra(words: &[&str]) -> bool {
    let extra = |word: &&str| EXTRAS.contains(word);
    words.last().is_some_and(|last| {
        if is_year(last) {
            words.iter().any(extra)
        } else {
            IssueNumber::parse(last).is_some() || words.iter().all(extra)
        }
    })
}

/// The title in a directory's name: `Daredevil` for `Daredevil v1 (1964-1998)`
/// and for `Daredevil (1964)`. Empty where the name opens with a volume.
#[must_use]
pub fn directory_title(name: &str) -> String {
    let text = without_asides(name);
    let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let end = last_volume(&text).map_or(text.len(), |volume| volume.start);
    title_before(&text, end)
}

/// Whether a directory's name is a volume or a range of them and says nothing
/// else outside parentheses: `v1`, or `V1 (1961-1996)`.
#[must_use]
pub fn is_bare_volume(name: &str) -> bool {
    is_a_volume(without_asides(name).trim())
}

fn title_before(text: &str, end: usize) -> String {
    let title = text[..end].trim_start_matches(SEPARATORS);
    title.trim_end_matches(TITLE_END).to_owned()
}

/// `text` with a space for each underscore, which only stands in for one.
fn spaced(text: &str) -> String {
    let words = text.split(SPACES).filter(|word| !word.is_empty());
    words.collect::<Vec<_>>().join(" ")
}

/// `name` without its extension, where it is a comic archive's.
fn comic_stem(name: &str) -> Option<&str> {
    let (stem, extension) = name.rsplit_once('.')?;
    let comic = COMICS.iter().any(|e| extension.eq_ignore_ascii_case(e));
    comic.then_some(stem)
}

/// What a name says once what is set aside is gone, or `None` for a chapter's.
fn read_text(stem: &str) -> Option<String> {
    let text = without_dates(&without_asides(&without_extensions(stem)));
    let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let chapter = chapter_number(&text).is_some() || last_marked(&text, &CHAPTERS).is_some();
    (!chapter).then_some(text)
}

/// [`read_issue_name`] without the extension, and with no regard to a volume
/// in parentheses or brackets. The second answer is whether a `#` marks the
/// number.
fn read_stem(stem: &str) -> Option<(IssueName, bool)> {
    let text = read_text(stem)?;
    let mut doubtful = None;
    for read in (0..text.len()).filter_map(|at| issue_at(&text, at)) {
        // The title of `District 10 - Foo 012` goes on after its dash.
        if read.0.certainty != Certainty::BesideACertainOne || read.0.subtitle.is_none() {
            return Some(read);
        }
        doubtful = doubtful.or(Some(read));
    }
    doubtful
}

/// The issue whose number's digits start at the byte `at`, and whether a `#`
/// marks them.
fn issue_at(text: &str, at: usize) -> Option<(IssueName, bool)> {
    let digits = digits_len(text.as_bytes().get(at..)?);
    if digits == 0 {
        return None;
    }
    let after = at + number_len(&text[at..])?;
    let minus = text[..at]
        .strip_suffix('-')
        .filter(|before| before.ends_with([' ', '_', '#']));
    let before = minus.unwrap_or(&text[..at]);
    let number = IssueNumber::parse(&text[before.len()..after])?;
    let marked = before.trim_end_matches(SPACES).strip_suffix('#');
    let hash = marked.is_some();
    let before = marked.unwrap_or(before);
    let follows = if hash {
        follows_a_number_to_a_hash(before)
    } else {
        follows_a_number(before, minus.is_some())
    };
    if !before.ends_with(SEPARATORS) || follows {
        return None;
    }
    let head = before.trim_start_matches(SEPARATORS);
    let head = head.trim_end_matches(TITLE_END);
    if is_a_count(head) || numbers_something_else(&text[..at], digits) {
        return None;
    }

    let rest = &text[after..];
    let count = count_len(rest.trim_start_matches(SPACES));
    let rest = count.map_or(rest, |len| &rest.trim_start_matches(SPACES)[len..]);
    let certain =
        hash || count.is_some() || digits == 3 || (digits > 1 && text[at..].starts_with('0'));
    if !certain && is_year(&text[at..at + digits]) {
        return None;
    }
    let subtitle = subtitle(rest, certain)?;

    let volume = last_volume(head);
    let run = volume.as_ref().is_some_and(|v| v.end == head.len());
    let (before, between) = match volume {
        Some(v) => (title_before(head, v.start), &head[v.end..]),
        None => (head.to_owned(), ""),
    };
    let extras = only_extras(between);
    // The `vN` takes the punctuation after it along: `Vol. 2, Annual #N`.
    let title = match between.trim_start_matches(|c: char| !c.is_alphanumeric()) {
        "" => before,
        // The `vN` is a run's here too, and part of no title but one it opens.
        between if extras && !before.is_empty() => format!("{before} {between}"),
        _ => head.to_owned(),
    };
    if !title.contains(char::is_alphanumeric) {
        return None;
    }
    let certainty = match (certain, extras) {
        (true, true) => Certainty::Certain,
        (false, true) => Certainty::BesideACertainOne,
        (true, false) => Certainty::BesideItsWords,
        (false, false) => return None,
    };
    let issue = IssueName {
        title: spaced(&title),
        number,
        subtitle: (!subtitle.is_empty()).then(|| spaced(subtitle)),
        certainty,
        run,
    };
    Some((issue, hash))
}

/// The subtitle in what follows a number, empty for none. `None` where the
/// number is no issue's: something other than a subtitle follows, a range, a
/// volume or an episode among it, or, after a doubtful number, a dash without
/// a space on both sides, as in `2-in-One`.
fn subtitle(rest: &str, certain: bool) -> Option<&str> {
    let spaced = rest.trim_start_matches(SPACES);
    let year = certain && spaced.get(..4).is_some_and(is_year);
    let rest = if year { &spaced[4..] } else { rest };
    let tail = rest.trim_start_matches(SPACES);
    if tail.is_empty() {
        return Some("");
    }
    let dashed = tail.strip_prefix('-')?;
    let subtitle = dashed.trim_start_matches(SEPARATORS);
    // A dash with a space on both sides parts a subtitle: `100 - 100 Ways`.
    let parted = rest.starts_with(SPACES) && dashed.starts_with(SPACES);
    let starts_a_range = !parted && subtitle.starts_with(|c: char| c.is_ascii_digit());
    let a_number = IssueNumber::parse(subtitle.trim_start_matches('#')).is_some();
    let marked = last_volume(subtitle).is_some() || last_marked(subtitle, &EPISODES).is_some();
    let reads = (certain || parted) && !starts_a_range && !a_number && !marked;
    (subtitle.is_empty() || reads).then_some(subtitle)
}

/// Whether the number after `before` ends a range or a list: `504-507`,
/// `001 -008`, `001 & 002` or `001, 002`. In `404 - 012`, with a space on both
/// sides of the dash, the first number is the title's. `minus` is whether a
/// dash after `before` was taken for the number's sign.
fn follows_a_number(before: &str, minus: bool) -> bool {
    let first = before.trim_end_matches([' ', '-', '_', '&', ',']);
    let gap = &before[first.len()..];
    let half_spaced = if gap.contains('-') {
        gap.starts_with('-') || gap.ends_with('-')
    } else {
        minus
    };
    ends_in_a_number(first) && (half_spaced || gap.contains(['&', ',']))
}

/// [`follows_a_number`] for a number that a `#` marks. After a comma it is the
/// issue's, and the number before it the run's (`Vol. 2, #N`) or the title's
/// (`2099, #N`), unless a `#` marks both, as in a list.
fn follows_a_number_to_a_hash(before: &str) -> bool {
    let first = before.trim_end_matches([' ', '-', '_', '&', ',']);
    let gap = &before[first.len()..];
    let a_runs = last_volume(first).is_some_and(|v| v.end == first.len());
    let digits = |c: char| c.is_ascii_alphanumeric() || c == '.';
    let first_marked = (first.trim_end_matches(digits).trim_end_matches(SPACES)).ends_with('#');
    let parted = a_runs || (gap.contains(',') && !first_marked);
    follows_a_number(before, false) && (gap.contains('&') || !parted)
}

/// Whether the last word of `before` makes the number after it, of `digits`
/// digits, a volume's, a chapter's or a part's.
fn numbers_something_else(before: &str, digits: usize) -> bool {
    let (_, word) = word_before(before);
    let word = word.as_str();
    VOLUMES.contains(&word)
        || CHAPTERS.contains(&word)
        || EPISODES.contains(&word)
        || (digits < 3 && PARTS.contains(&word))
}

/// The word that marks a number standing after `before`, in lower case, and
/// where it starts. A word that a digit runs into marks nothing, as the `v` of
/// `1v0k`.
fn word_before(before: &str) -> (usize, String) {
    let end = before.trim_end_matches(MARK_GAP);
    let start = end.trim_end_matches(is_of_a_word).len();
    if end[..start].ends_with(|c: char| c.is_ascii_digit()) {
        return (end.len(), String::new());
    }
    (start, end[start..].to_lowercase())
}

/// Whether `c` belongs to the word around it: a letter with a case, or an
/// accent written as a character of its own. Chinese, Japanese and Korean
/// letters have no case, and `漫画v01` is a volume.
fn is_of_a_word(c: char) -> bool {
    c.is_lowercase() || c.is_uppercase() || ('\u{300}'..='\u{36f}').contains(&c)
}

/// Where the last number that one of `words` marks stands, the word with it.
fn last_marked(text: &str, words: &[&str]) -> Option<Range<usize>> {
    text.char_indices().rev().find_map(|(at, _)| {
        let len = number_len(&text[at..])?;
        let (start, word) = word_before(&text[..at]);
        words.contains(&word.as_str()).then_some(start..at + len)
    })
}

fn only_extras(words: &str) -> bool {
    words
        .split(|c: char| !c.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .all(|word| EXTRAS.contains(&word.to_lowercase().as_str()))
}

/// Where the last volume in `text` stands, marked by a word or as `第2巻` or
/// `2巻`.
fn last_volume(text: &str) -> Option<Range<usize>> {
    let counted = text.rmatch_indices('巻').find_map(|(at, counter)| {
        let before = text[..at].trim_end_matches(|c: char| c.is_ascii_digit());
        let start = before.strip_suffix('第').unwrap_or(before).len();
        (before.len() < at).then_some(start..at + counter.len())
    });
    let marked = last_marked(text, &VOLUMES);
    counted.into_iter().chain(marked).max_by_key(|v| v.end)
}

/// Whether `text` is a volume and nothing more: `v01`, or a range, `v01-03` or
/// `v01-v03`.
fn is_a_volume(text: &str) -> bool {
    last_volume(text).is_some_and(|v| {
        let first = text[..v.start].trim_end_matches(SEPARATORS);
        let last = text[v.end..].trim_start_matches(SPACES);
        let digits = last
            .strip_prefix('-')
            .map_or(last, |last| last.trim_start_matches(SPACES));
        let ends = last.is_empty()
            || (digits.len() < last.len() && digits_len(digits.as_bytes()) == digits.len());
        ends && (first.is_empty() || is_a_volume(first))
    })
}

/// `stem` without the comic extensions left inside it, as in
/// `Aquaman V4 001.cbr (1991)`.
fn without_extensions(stem: &str) -> String {
    let mut parts = stem.split('.');
    let mut text = parts.next().unwrap_or_default().to_owned();
    for part in parts {
        let extension = COMICS.iter().find(|e| {
            part.get(..e.len())
                .is_some_and(|start| start.eq_ignore_ascii_case(e))
                && !part[e.len()..].starts_with(char::is_alphanumeric)
        });
        if let Some(e) = extension {
            text.push_str(&part[e.len()..]);
        } else {
            text.push('.');
            text.push_str(part);
        }
    }
    text
}

/// Where each group in parentheses or brackets stands, an inner one with the
/// one around it, to the end of `text` where one never closes.
fn asides(text: &str) -> Vec<Range<usize>> {
    let mut found = Vec::new();
    let mut depth = 0_usize;
    let mut from = 0;
    for (at, c) in text.char_indices() {
        match c {
            '(' | '[' => {
                if depth == 0 {
                    from = at;
                }
                depth += 1;
            }
            ')' | ']' if depth > 0 => {
                depth -= 1;
                if depth == 0 {
                    found.push(from..at + 1);
                }
            }
            _ => {}
        }
    }
    if depth > 0 {
        found.push(from..text.len());
    }
    found
}

/// `text` with each of its [`asides`] blanked. What says "of N" loses only its
/// brackets: `(of 06)` after a number, and `[1 of 3]`.
fn without_asides(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut from = 0;
    for aside in asides(text) {
        out.push_str(&text[from..aside.start]);
        out.push(' ');
        let group = text[aside.clone()].trim_end_matches([')', ']']);
        if says_of(group, &out) {
            out.push_str(&group[1..]);
            out.push(' ');
        }
        from = aside.end;
    }
    out.push_str(&text[from..]);
    out
}

/// Whether `group`, its opening bracket first and no closing one, is
/// `(of 06)` with a number `before` it, or `[1 of 3]`. `(1 of 3)` is neither:
/// it marks a part of a volume, as [`crate::part_number`] reads it.
fn says_of(group: &str, before: &str) -> bool {
    let is_count = |text: &str| count_len(text) == Some(text.len());
    let inside = &group[1..];
    let digits = digits_len(inside.as_bytes());
    if digits == 0 {
        return is_count(inside) && ends_in_a_number(before.trim_end());
    }
    group.starts_with('[') && is_count(inside[digits..].trim_start())
}

/// `text` with each date blanked: a year and a month, with or without a day.
/// A month or a day of `00` is one nobody knew.
fn without_dates(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut skip_to = 0;
    for (at, c) in text.char_indices() {
        if at < skip_to {
            continue;
        }
        match date_len(&text[at..]) {
            Some(len) if !text[..at].ends_with(char::is_alphanumeric) => {
                out.push(' ');
                skip_to = at + len;
            }
            _ => out.push(c),
        }
    }
    out
}

fn date_len(text: &str) -> Option<usize> {
    let two = |at: usize| {
        let digits = text.get(at..at + 3)?.strip_prefix('-')?;
        (digits_len(digits.as_bytes()) == 2).then_some(at + 3)
    };
    if !is_year(text.get(..4)?) {
        return None;
    }
    let month = two(4)?;
    let end = two(month).unwrap_or(month);
    (!text[end..].starts_with(char::is_alphanumeric)).then_some(end)
}

/// Whether `text` is four digits from 1900 to 2099.
fn is_year(text: &str) -> bool {
    text.len() == 4
        && digits_len(text.as_bytes()) == 4
        && (text.starts_with("19") || text.starts_with("20"))
}

/// The length of the `of 12` that `text` starts with.
fn count_len(text: &str) -> Option<usize> {
    let spaced = text.get(..2)?.eq_ignore_ascii_case("of") && text[2..].starts_with(SPACES);
    if !spaced {
        return None;
    }
    let digits = digits_len(&text.as_bytes()[3..]);
    (digits > 0).then_some(3 + digits)
}

/// Whether `head` ends in `02 of`, so that the number after it counts the
/// issues.
fn is_a_count(head: &str) -> bool {
    head.rsplit_once(SPACES)
        .is_some_and(|(number, of)| of.eq_ignore_ascii_case("of") && ends_in_a_number(number))
}

/// Whether `text` ends in a digit, or in a digit and one letter.
fn ends_in_a_number(text: &str) -> bool {
    let digits = text
        .strip_suffix(|c: char| c.is_ascii_alphabetic())
        .unwrap_or(text);
    digits.ends_with(|c: char| c.is_ascii_digit())
}

/// The length of the number `text` starts with, its fraction and its letter
/// with it.
fn number_len(text: &str) -> Option<usize> {
    let whole = digits_len(text.as_bytes());
    if whole == 0 {
        return None;
    }
    let fraction = text[whole..]
        .strip_prefix('.')
        .map_or(0, |fraction| digits_len(fraction.as_bytes()));
    let digits = whole + if fraction > 0 { fraction + 1 } else { 0 };
    let letter = text[digits..].starts_with(|c: char| c.is_ascii_alphabetic());
    Some(digits + usize::from(letter))
}

fn digits_len(text: &[u8]) -> usize {
    text.iter().take_while(|b| b.is_ascii_digit()).count()
}

#[cfg(test)]
mod tests;
