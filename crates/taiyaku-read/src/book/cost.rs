//! What a document would cost to parse, counted before the parser takes it.
//!
//! `roxmltree` 0.21 bounds an entity's depth, ten references inside one
//! another, and the references inside one reference, 255. It bounds neither
//! how often a document may refer to an entity nor what the references expand
//! to, and it copies each into the text or the attribute it stands in: one
//! entity of a megabyte, named a thousand times by a file of two kilobytes,
//! takes gigabytes. It also finds a name by going through a list (the entities
//! declared, an element's attributes so far, the namespaces in force), so a
//! small file can hold it for hours. Its attributes have no limit to set, and
//! its nodes have one ([`super::MAX_NODES`]).
//!
//! What is counted is never less than what the parser would meet. It may be
//! more, a comment's text being read as any other, which costs nothing where
//! the limits stand far out from what books hold.

use std::collections::{HashMap, HashSet};

use super::{MAX_NODES, MAX_TEXT_BYTES};

/// How deep the parser follows an entity's references into other entities.
const MAX_ENTITY_DEPTH: usize = 10;

/// What a piece of a document gives the parser, its entities expanded.
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
struct Cost {
    /// Bytes of markup and text, those of a reference and of what it expands
    /// to both among them, and what the parser compares to find an entity or
    /// an attribute's double ([`compared`]).
    bytes: u64,
    /// Attributes, and references to a declared entity: each is held apart,
    /// however little it holds.
    parts: u64,
    /// Tags, those that close an element among them.
    tags: u64,
    /// Attributes that declare a namespace.
    declarations: u64,
    /// How often an attribute with a prefix is compared with another.
    prefixed: u64,
}

impl Cost {
    /// `self` and `other`, each count put together by `with`.
    fn with(self, other: Self, with: fn(u64, u64) -> u64) -> Self {
        Self {
            bytes: with(self.bytes, other.bytes),
            parts: with(self.parts, other.parts),
            tags: with(self.tags, other.tags),
            declarations: with(self.declarations, other.declarations),
            prefixed: with(self.prefixed, other.prefixed),
        }
    }
}

/// What parsing `text` takes, in bytes: its own, those its entities expand to,
/// and what the parser compares to find each name. Refused where that is more
/// than [`MAX_TEXT_BYTES`], or where it holds too many attributes and
/// references.
pub(super) fn of(text: &str) -> Result<u64, String> {
    let mut count = Count::new(text);
    let cost = count.cost(text, 0)?;
    // A tag's or an attribute's namespace is looked for among those in force.
    // An element that declares one is given a list of its own of them all, each
    // looked for in the list so far.
    let names = count.namespaces.iter().map(|name| compared(name.len()));
    let names = names.fold(0, u64::saturating_add);
    let lookups = cost.declarations.saturating_mul(names);
    let lookups = lookups.saturating_add(cost.tags).saturating_add(cost.parts);
    // Two attributes with prefixes are compared by what the prefixes stand for.
    let addresses = cost.prefixed.saturating_mul(count.longest_address / 16);
    let bytes = cost.bytes.saturating_add(addresses);
    let bytes = bytes.saturating_add(lookups.saturating_mul(names));
    if bytes > MAX_TEXT_BYTES {
        return Err(format!(
            "more than {MAX_TEXT_BYTES} bytes to parse, its entities expanded and its names looked for"
        ));
    }
    if cost.parts > u64::from(MAX_NODES) {
        return Err(format!(
            "more than {MAX_NODES} attributes and references to entities"
        ));
    }
    Ok(bytes)
}

/// What comparing a name of `len` bytes with another takes, in bytes read: one,
/// and one more for each sixteen, which are compared at once.
fn compared(len: usize) -> u64 {
    1 + in_u64(len / 16)
}

fn in_u64(count: usize) -> u64 {
    u64::try_from(count).unwrap_or(u64::MAX)
}

struct Count<'t> {
    /// Each declared entity's values by its name: the parser takes the first
    /// of two that share one, and which that is cannot be told from a
    /// declaration standing in a comment.
    entities: HashMap<&'t str, Vec<&'t str>>,
    /// How many declarations the parser goes through to find an entity.
    declared: u64,
    /// What each entity costs, once counted.
    expanded: HashMap<&'t str, Cost>,
    /// The prefixes declared, an unprefixed declaration's `xmlns` among them.
    namespaces: HashSet<&'t str>,
    /// The most bytes a namespace declared stands for, its entities expanded.
    longest_address: u64,
}

impl<'t> Count<'t> {
    fn new(text: &'t str) -> Self {
        let entities = entities(text);
        Self {
            declared: in_u64(entities.values().map(Vec::len).sum()),
            entities,
            expanded: HashMap::new(),
            namespaces: HashSet::new(),
            longest_address: 0,
        }
    }

    /// What `text` costs, `depth` references deep.
    fn cost(&mut self, text: &'t str, depth: usize) -> Result<Cost, String> {
        let mut cost = Cost {
            bytes: in_u64(text.len()),
            ..Cost::default()
        };
        // Whether this stands in a tag; the quote its attribute's value opened
        // with, and the bytes counted by then where it declares a namespace;
        // and how many attributes the tag has. No value holds a `<`, so each
        // starts a tag afresh, whatever a comment before it left open.
        let mut tag = false;
        let mut value: Option<(u8, Option<u64>)> = None;
        let mut attributes = 0;
        for (at, byte) in text.bytes().enumerate() {
            match byte {
                b'<' => {
                    (tag, value, attributes) = (true, None, 0);
                    cost.tags += 1;
                }
                b'>' if value.is_none() => tag = false,
                b'"' | b'\'' if tag => match value {
                    None => {
                        let name = text[..at].trim_end_matches(is_space).strip_suffix('=');
                        let name = name.map(last_name);
                        let declares =
                            name.is_some_and(|n| n == "xmlns" || n.starts_with("xmlns:"));
                        let counted = cost.bytes.saturating_add(in_u64(at));
                        value = Some((byte, declares.then_some(counted)));
                        if let Some(name) = name {
                            cost.parts += 1;
                            attributes += 1;
                            let doubles = compared(name.len()).saturating_mul(attributes);
                            cost.bytes = cost.bytes.saturating_add(doubles);
                            if declares {
                                cost.declarations += 1;
                                self.namespaces.insert(name);
                            } else if name.contains(':') {
                                cost.prefixed += attributes;
                            }
                        }
                    }
                    Some((quote, from)) if quote == byte => {
                        if let Some(from) = from {
                            let address =
                                cost.bytes.saturating_add(in_u64(at)).saturating_sub(from);
                            self.longest_address = self.longest_address.max(address);
                        }
                        value = None;
                    }
                    Some(_) => {}
                },
                b'&' if !self.entities.is_empty() => {
                    let name = first_name(&text[at + 1..]);
                    if text[at + 1 + name.len()..].starts_with(';')
                        && self.entities.contains_key(name)
                    {
                        let looked_for = Cost {
                            bytes: compared(name.len()).saturating_mul(self.declared),
                            parts: 1,
                            ..Cost::default()
                        };
                        let expanded = self.expanded(name, depth + 1)?;
                        cost = cost
                            .with(looked_for, u64::saturating_add)
                            .with(expanded, u64::saturating_add);
                    }
                }
                _ => {}
            }
        }
        Ok(cost)
    }

    /// What the entity `name` expands to, referred to `depth` references deep.
    fn expanded(&mut self, name: &'t str, depth: usize) -> Result<Cost, String> {
        if depth > MAX_ENTITY_DEPTH {
            // One that refers to itself among them. Refused at once, so that
            // no entity is counted again and again on the way to this.
            return Err(format!(
                "its entities refer to one another more than {MAX_ENTITY_DEPTH} deep"
            ));
        }
        if let Some(&cost) = self.expanded.get(name) {
            return Ok(cost);
        }
        let mut most = Cost::default();
        for value in self.entities.get(name).cloned().unwrap_or_default() {
            most = most.with(self.cost(value, depth)?, u64::max);
        }
        self.expanded.insert(name, most);
        Ok(most)
    }
}

/// Every entity `text` declares with a value of its own, by name. One
/// declared elsewhere (`SYSTEM`, `PUBLIC`) has none, as nothing is fetched.
fn entities(text: &str) -> HashMap<&str, Vec<&str>> {
    let mut entities: HashMap<&str, Vec<&str>> = HashMap::new();
    // From just past each `<!ENTITY`, not past the declaration it opens: one
    // written in a comment ends wherever its quote next stands, and what lies
    // between may declare others.
    for (at, opening) in text.match_indices("<!ENTITY") {
        let rest = text[at + opening.len()..].trim_start_matches(is_space);
        // A parameter entity's `%`. The parser keeps one with the others.
        let rest = rest
            .strip_prefix('%')
            .unwrap_or(rest)
            .trim_start_matches(is_space);
        let name = first_name(rest);
        let rest = rest[name.len()..].trim_start_matches(is_space);
        let Some(quote) = rest.chars().next().filter(|c| matches!(c, '"' | '\'')) else {
            continue;
        };
        if let Some(value) = rest[1..].split_once(quote).map(|(value, _)| value) {
            entities.entry(name).or_default().push(value);
        }
    }
    entities
}

/// XML's whitespace and no other: a name may hold what Unicode calls a space
/// (U+1680), and one cut short there would be looked for by the wrong name.
fn is_space(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\r')
}

/// Whether `c` ends a name: what no XML name holds and may stand after one.
fn ends_name(c: char) -> bool {
    is_space(c) || matches!(c, '&' | ';' | '<' | '>' | '=' | '/' | '"' | '\'')
}

/// What stands before the first character of `text` that ends a name.
fn first_name(text: &str) -> &str {
    text.find(ends_name).map_or(text, |end| &text[..end])
}

/// The name `text` ends on, whitespace after it left out.
fn last_name(text: &str) -> &str {
    let text = text.trim_end_matches(is_space);
    // Each character that ends a name is one byte long.
    text.rfind(ends_name).map_or(text, |at| &text[at + 1..])
}

#[cfg(test)]
mod tests;
