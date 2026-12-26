//! The italic and bold a book's stylesheets set, read without a CSS engine.
//!
//! Only what marks need is read: `font-style` and `font-weight`, set by a
//! rule whose selector is one class (`.it`) or one tag and one class
//! (`span.it`). Anything else, from descendant selectors to `@media` blocks,
//! is skipped, so a book is never refused over CSS and a rule the scanner
//! cannot place never marks text it was not meant for.

use std::{collections::HashMap, rc::Rc};

/// What a rule or attribute says of an element's italic and bold; `None` says
/// nothing, so the state it inherits stands.
#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub(super) struct Style {
    pub italic: Option<bool>,
    pub bold: Option<bool>,
}

impl Style {
    /// `later` laid over `self`: what it says wins, what it leaves unsaid stays.
    fn then(self, later: Style) -> Style {
        Style {
            italic: later.italic.or(self.italic),
            bold: later.bold.or(self.bold),
        }
    }
}

impl From<Winner> for Style {
    fn from(winner: Winner) -> Self {
        Self {
            italic: winner.italic.map(|(_, on)| on),
            bold: winner.bold.map(|(_, on)| on),
        }
    }
}

/// The sheets a document answers to, in the order it reads them.
#[derive(Clone, Default, Debug)]
pub(super) struct Styles {
    sheets: Vec<Rc<Sheet>>,
}

/// What one stylesheet's rules say, selector by selector in the order they
/// stand: what is kept of a sheet that several documents link each beside
/// others, since a [`Sheet`] of each would take many times its text.
#[derive(Default, Debug)]
pub(super) struct Rules {
    /// Each selector's tag, in lowercase, and class.
    names: String,
    /// Where each selector's tag ends in `names`, where its class does, and
    /// what its rule says.
    selectors: Vec<(usize, usize, Style)>,
}

/// The rules of one stylesheet, or of several laid one after another, kept by
/// the class each names and folded as they are laid: a class named by any
/// number of rules is held once, and an element is matched by looking up each
/// of its classes.
///
/// Classes and tags are numbered, so that the rules naming both are one map
/// and not one for each class, which for a sheet of nothing but such rules
/// would take several times the memory.
#[derive(Default, Debug)]
pub(super) struct Sheet {
    classes: HashMap<String, Class>,
    /// Each tag's number, by the tag in lowercase.
    tags: HashMap<String, usize>,
    /// The rules naming a class and a tag, by the numbers of the two.
    tagged: HashMap<(usize, usize), Winner>,
    /// How many selectors were laid.
    order: usize,
}

#[derive(Debug)]
struct Class {
    number: usize,
    /// The rules naming the class alone.
    any: Winner,
}

/// What the last rule to set each property says, with that rule's place in its
/// sheet, since among rules of one weight the later one wins however the
/// element's class attribute lists the classes.
#[derive(Clone, Copy, Default, Debug)]
struct Winner {
    italic: Option<(usize, bool)>,
    bold: Option<(usize, bool)>,
}

impl Winner {
    /// The later of the two for each property.
    fn or_later(self, other: Self) -> Self {
        Self {
            italic: self.italic.max(other.italic),
            bold: self.bold.max(other.bold),
        }
    }
}

impl Rules {
    /// The rules of `css`, or `None` where they come to more than `room` to
    /// keep ([`Self::kept`]). What cannot be read is skipped. The text is let go
    /// here: it can hold megabytes of fonts and pictures beside a few rules.
    pub fn of(css: String, room: usize) -> Option<Self> {
        let mut rules = Self::default();
        let css = without_comments(css);
        let mut rest = css.as_str();
        while let Some(stop) = rest.find(['{', ';']) {
            let prelude = rest[..stop].trim();
            let opens_block = rest.as_bytes()[stop] == b'{';
            rest = &rest[stop + 1..];
            if !opens_block {
                continue;
            }
            let (body, after) = block(rest);
            rest = after;
            if prelude.starts_with('@') {
                continue;
            }
            let style = declarations(body);
            if style == Style::default() {
                continue;
            }
            for selector in prelude.split(',') {
                if let Some((tag, class)) = simple_selector(selector.trim()) {
                    // Before each is kept, since what a file's text can name
                    // comes to many times what may be.
                    let more = SELECTOR_KEPT + tag.len() + class.len();
                    if rules.kept() + more > room {
                        return None;
                    }
                    let names = &mut rules.names;
                    names.extend(tag.chars().map(|c| c.to_ascii_lowercase()));
                    let tag_end = names.len();
                    names.push_str(class);
                    rules.selectors.push((tag_end, names.len(), style));
                }
            }
        }
        rules.names.shrink_to_fit();
        rules.selectors.shrink_to_fit();
        Some(rules)
    }

    pub fn is_empty(&self) -> bool {
        self.selectors.is_empty()
    }

    /// The bytes these are kept in.
    pub fn kept(&self) -> usize {
        self.names.len() + SELECTOR_KEPT * self.selectors.len()
    }

    /// What laying these over a sheet takes ([`Sheet::lay`]), as bytes that
    /// could be read in the time: about those they are kept in, and a selector's
    /// again for one that names a tag, which is looked up in three maps, not one.
    pub fn bytes(&self) -> u64 {
        let ends = self.selectors.iter().map(|&(_, end, _)| end);
        let tagged = std::iter::once(0)
            .chain(ends)
            .zip(&self.selectors)
            .filter(|&(start, &(tag_end, ..))| tag_end > start)
            .count();
        u64::try_from(self.kept() + SELECTOR_KEPT * tagged).unwrap_or(u64::MAX)
    }
}

/// The bytes a selector is kept in beside its names.
const SELECTOR_KEPT: usize = size_of::<(usize, usize, Style)>();

impl Sheet {
    /// Lay `rules` over those laid before.
    pub fn lay(&mut self, rules: &Rules) {
        let mut start = 0;
        for &(tag_end, end, style) in &rules.selectors {
            let (tag, class) = (&rules.names[start..tag_end], &rules.names[tag_end..end]);
            start = end;
            let number = self.classes.len();
            let class = self.classes.entry(class.to_owned()).or_insert(Class {
                number,
                any: Winner::default(),
            });
            let winner = if tag.is_empty() {
                &mut class.any
            } else {
                let number = self.tags.len();
                let tag = *self.tags.entry(tag.to_owned()).or_insert(number);
                self.tagged.entry((class.number, tag)).or_default()
            };
            *winner = winner.or_later(Winner {
                italic: style.italic.map(|on| (self.order, on)),
                bold: style.bold.map(|on| (self.order, on)),
            });
            self.order += 1;
        }
    }
}

impl Styles {
    /// `sheets`, each laid over those before it.
    pub fn new(sheets: impl IntoIterator<Item = Rc<Sheet>>) -> Self {
        Self {
            sheets: sheets.into_iter().collect(),
        }
    }

    /// The style of an element named `tag` with the space-separated `classes`
    /// and the given `style` attribute. A rule naming the tag outranks one
    /// naming the class alone, among equals the later in the source wins, and
    /// the attribute outranks all, as in CSS.
    pub fn of(&self, tag: &str, classes: &str, style_attr: Option<&str>) -> Style {
        // Case-blind, as a rule's tag is lowercased when read and the
        // element's may not be.
        let tag = tag.to_ascii_lowercase();
        let (mut any, mut tagged) = (Style::default(), Style::default());
        for sheet in &self.sheets {
            let (mut of_any, mut of_tag) = (Winner::default(), Winner::default());
            let tag = sheet.tags.get(&tag);
            for class in classes
                .split_whitespace()
                .filter_map(|class| sheet.classes.get(class))
            {
                of_any = of_any.or_later(class.any);
                if let Some(winner) = tag.and_then(|tag| sheet.tagged.get(&(class.number, *tag))) {
                    of_tag = of_tag.or_later(*winner);
                }
            }
            any = any.then(of_any.into());
            tagged = tagged.then(of_tag.into());
        }
        let style = any.then(tagged);
        match style_attr {
            Some(attr) => style.then(declarations(attr)),
            None => style,
        }
    }
}

/// `css` without its comments, taken out where it stands: it can be as long as
/// a file's text may, and a copy would be held beside it.
fn without_comments(css: String) -> String {
    let mut bytes = css.into_bytes();
    let (mut kept, mut at) = (0, 0);
    while at < bytes.len() {
        if bytes[at..].starts_with(b"/*") {
            let inside = at + 2;
            let end = bytes[inside..].windows(2).position(|pair| pair == b"*/");
            at = end.map_or(bytes.len(), |end| inside + end + 2);
        } else {
            bytes[kept] = bytes[at];
            kept += 1;
            at += 1;
        }
    }
    bytes.truncate(kept);
    // Whole characters were taken out, so what is left is UTF-8.
    String::from_utf8(bytes).unwrap_or_default()
}

/// The text up to the `}` closing a block already opened, and what follows it.
/// Nested braces (an `@media` block's rules) are counted so the block ends at
/// its own close.
fn block(text: &str) -> (&str, &str) {
    let mut depth = 1;
    for (at, c) in text.char_indices() {
        match c {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if depth == 0 {
                    return (&text[..at], &text[at + 1..]);
                }
            }
            _ => {}
        }
    }
    (text, "")
}

/// `selector` as the (tag, class) it names, when it names exactly a class, its
/// tag then empty, or a tag with a class, and nothing else.
fn simple_selector(selector: &str) -> Option<(&str, &str)> {
    let (tag, class) = selector.split_once('.')?;
    let ident = |s: &str| {
        s.chars()
            .all(|c| c.is_alphanumeric() || c == '-' || c == '_')
    };
    if !ident(tag) || class.is_empty() || !ident(class) {
        return None;
    }
    Some((tag, class))
}

/// What the `font-style` and `font-weight` declarations in `text` say, the
/// last of each winning.
fn declarations(text: &str) -> Style {
    let mut style = Style::default();
    for declaration in text.split(';') {
        let Some((name, value)) = declaration.split_once(':') else {
            continue;
        };
        let is = |property: &str| name.trim().eq_ignore_ascii_case(property);
        let (is_style, is_weight) = (is("font-style"), is("font-weight"));
        // Before the value is copied: another's can be a whole picture.
        if !is_style && !is_weight {
            continue;
        }
        let value = value.to_ascii_lowercase().replace("!important", "");
        match value.trim() {
            "italic" | "oblique" if is_style => style.italic = Some(true),
            "normal" if is_style => style.italic = Some(false),
            "bold" | "bolder" if is_weight => style.bold = Some(true),
            "normal" | "lighter" if is_weight => style.bold = Some(false),
            number if is_weight => {
                if let Ok(weight) = number.parse::<u32>() {
                    style.bold = Some(weight >= 600);
                }
            }
            _ => {}
        }
    }
    style
}

#[cfg(test)]
mod tests;
