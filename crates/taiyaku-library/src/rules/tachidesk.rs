//! Tachidesk's download layout, `mangas/<source (LANG)>/<title>/<chapter>`,
//! read from a scan entry's `rel_path` wherever it sits under a root
//! (`docs/superpowers/specs/2026-12-02-content-matching-chapters-design.md`,
//! §2): the title names the series, every file is a chapter, and `LANG`
//! gives the language. `thumbnails/` beside `mangas/` holds the covers
//! Tachidesk saved, no book.
//!
//! Like [`super::Engine`], the layout is read from the names a scan already
//! wrote and never from the disk.

/// The name of the directory Tachidesk downloads its chapters into.
pub(crate) const MANGAS: &str = "mangas";

/// The name of the directory beside [`MANGAS`] holding the covers.
const THUMBNAILS: &str = "thumbnails";

/// What the layout reads from one chapter's `rel_path`.
#[derive(Debug, PartialEq)]
pub(crate) struct LayoutChapter<'a> {
    /// The title directory's name as written: the chapter's series.
    pub title: &'a str,
    /// The source's tag lower-cased; `None` for `ALL`, Tachidesk's tag for a
    /// source of several languages, which names none of them.
    pub language: Option<String>,
}

/// What the layout reads from `rel_path`: a path of at least four names whose
/// fourth from the end is exactly [`MANGAS`] and whose third from the end,
/// the source, ends in a tag ([`tag`]). The second from the end is the title
/// and the last the chapter, an archive or a directory. `None` for any other
/// path, so a person's own `mangas/<genre>/<title>/` tree, with no tag, is
/// read as any other directory is.
#[must_use]
pub(crate) fn chapter(rel_path: &str) -> Option<LayoutChapter<'_>> {
    // The last name is the chapter, whatever it is called.
    let mut above = rel_path.rsplit('/').skip(1);
    let title = above.next()?;
    let source = above.next()?;
    if above.next()? != MANGAS {
        return None;
    }
    let tag = tag(source)?;
    Some(LayoutChapter {
        title,
        language: (!tag.eq_ignore_ascii_case("all")).then(|| tag.to_ascii_lowercase()),
    })
}

/// The directory holding the first name in `rel_path` that is exactly
/// `thumbnails`, the last name included; `""` at the root, `None` where no
/// name is. The first, so a directory named `thumbnails` inside the covers'
/// is theirs too.
#[must_use]
pub(crate) fn thumbnails_dir(rel_path: &str) -> Option<&str> {
    dirs_holding(rel_path, THUMBNAILS).next()
}

/// The directory holding each name in `rel_path` that is exactly `wanted`,
/// outermost first; `""` for a name at the root.
pub(crate) fn dirs_holding<'a>(
    rel_path: &'a str,
    wanted: &'a str,
) -> impl Iterator<Item = &'a str> {
    // A scan writes every `rel_path` with `/` between its names, so each
    // name starts one past the end of the one before.
    rel_path
        .split('/')
        .scan(0, |start, name| {
            let at = *start;
            *start += name.len() + 1;
            Some((at, name))
        })
        .filter(move |&(_, name)| name == wanted)
        .map(move |(at, _)| &rel_path[..at.saturating_sub(1)])
}

/// The tag ending `source`: a space, `(`, a language tag, and `)` at its
/// very end. A language tag is two or three ASCII letters, then any number of
/// `-` and two to eight ASCII letters or digits (`EN`, `PT-BR`, `ES-419`,
/// `ZH-HANS`, in any case), so `(1984)` or `(Digital)`, as in a person's own
/// `mangas/Dragon Ball (1984)/`, is no tag. The last group is the tag, so
/// `Comick (Unoriginal) (ALL)` is tagged `ALL`.
fn tag(source: &str) -> Option<&str> {
    let (_, tag) = source.strip_suffix(')')?.rsplit_once(" (")?;
    let mut subtags = tag.split('-');
    let primary = subtags.next()?;
    let language_like = (2..=3).contains(&primary.len())
        && primary.bytes().all(|b| b.is_ascii_alphabetic())
        && subtags.all(|subtag| {
            (2..=8).contains(&subtag.len()) && subtag.bytes().all(|b| b.is_ascii_alphanumeric())
        });
    language_like.then_some(tag)
}

#[cfg(test)]
mod tests;
