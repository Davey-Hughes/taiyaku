//! The read queries a browse screen needs, with the per-root permission
//! filter applied in SQL rather than after it.
//!
//! Spec C1 §5. One responsibility: reading rows for a screen. Nothing here
//! writes, and nothing here formats — `taiyaku-serve`'s `library_api` turns
//! these into JSON.
//!
//! A work marked missing (`work.missing_since`, O91) is left out of every
//! listing, each listing's own SQL saying so, since no directory holds a file
//! of it to open; [`work`] and [`visible_members`] still read it, so the
//! reader can answer it with that reason rather than as no work at all.
//!
//! # The filter, which is the reason this module exists rather than a handful
//! # of queries at the call sites
//!
//! Every public function but [`held_in`] takes the caller's [`Access`]:
//! `Every` applies no filter, `Only` keeps what lies under its directories, and
//! **`Only` with no directory keeps nothing** — its clause is a false literal, never
//! a clause left out, so a grant emptied by any path cannot read as every
//! library ([`Access::grant_clause`]). `held_in` reads no grant, and its doc
//! says how its caller applies one.
//!
//! The filter is applied to **editions**: an edition survives if its members
//! do, and a work is listed if it keeps at least one edition. A member is
//! under each directory it has a `member_root` row for that holds an entry of
//! its digest or one at its path not found empty (`held_by`), or whose walk
//! reaches its path ([`member_under`]), so a copy held in two libraries is
//! read through either grant (overlapping-libraries spec §3.4). A member under
//! no directory — every member of every imported work — has no row, and
//! `EXISTS` over none is false, so that case needs no branch.
//!
//! A listing narrowed to one library, or to a group's libraries together, reads
//! the directories they reach and the grant allows in place of the grant, so a
//! library's page lists what an account granted only that library would see.
//!
//! An **alignment** names two editions, so it survives only if *both* of them
//! do — both inside the directories the listing reads, and both seen whole by
//! the account, since its runs and counts are in the full numbering of each
//! (spec §3.8). One clause says so — `pair_clause` — and `alignments_of`,
//! `WorkCard::aligned` and `SeriesCard::aligned` all read it, since a grid
//! drawing `⇄ 1` beside a work page listing no pair is one screen
//! contradicting itself.
//!
//! Filtering after the query was the alternative and is wrong twice over: it
//! reads rows the caller may not see into memory before deciding, and it makes
//! every count (`works`, `editions`, `aligned`) a number computed over the
//! unfiltered set.
//!
//! # Every placeholder in these queries is anonymous `?`, never `?1`
//!
//! SQLite numbers an anonymous parameter *one higher than the largest index
//! assigned so far*, so a single `?3` earlier in a statement pushes the
//! following `?`s to 4 and 5 — and a query built by concatenating a caller's
//! fragment onto a generated `IN (?,?)` cannot know what those indices are.
//! So `WHERE e.work_id = ?3 AND … IN (?,?)` counts **five** parameters, not
//! three, and `rusqlite` refuses the call.
//!
//! A constant statement with a single parameter is no exception: a generated
//! `IN (?,?)` spliced into one that carried `?1` would put that `?1` and
//! anonymous holes in one statement, the mix described above, and a rule with
//! standing exceptions is one a later edit will mis-remember. (The
//! hand-written `INSERT`s in the `tests` submodule are fixtures, not queries,
//! and are outside this.)
//!
//! Anonymous-only means the binding order is the **text order of the
//! statement**, and that is the whole rule: each function pushes its
//! parameters in the order the fragments it splices appear in the SQL, reading
//! left to right from the `SELECT` list. Every group a filter contributes is
//! the grant's directories ([`Access::bound`]), and a narrowing to a library or
//! a group swaps the grant for its share of it (see [`library_scope`],
//! [`group_scope`]) rather than adding a parameter of its own.

// **Imported rather than written `std::collections::HashMap` inline, and that
// is load-bearing for the mutation harness.** `cargo-mutants` replaces a
// function body with a literal it generates — `Ok(HashMap::new())` — and emits
// the short name, so with the path spelled out in full every such mutant would
// fail to *compile* and be reported `unviable`, which is a zero-survivor result
// that establishes nothing about the function.
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use rusqlite::{Connection, OptionalExtension as _, params_from_iter};

use crate::account::Access;
use crate::finished::Newest;
use crate::next_volume::Next;

mod search;
pub use search::search;

#[cfg(test)]
thread_local! {
    /// Counts every statement here, [`crate::finished`]'s and [`crate::next_volume`]'s.
    ///
    /// **A thread-local counter rather than `rusqlite`'s `trace` feature**,
    /// the same choice `proposals::tests`' one-sweep check made and for the
    /// same reason: no Cargo feature has to be turned on for a test to see
    /// it, and thread-local rather than a shared `static` so a test running
    /// concurrently on another thread cannot land inside this one's
    /// reset-then-read window.
    ///
    /// **Statements, not calls to a named function.** The claim worth holding
    /// is O85's — that a listing's cost does not grow with the number of works
    /// in it — and a call counter on the per-work loop would go to zero the
    /// moment that loop is deleted, passing for the wrong reason.
    pub(crate) static STATEMENTS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// `Connection::prepare`, counted in test builds.
///
/// **Every query in this module, [`crate::finished`] and [`crate::next_volume`]
/// goes through this or [`query_row`]**, so the count is their whole SQL cost
/// rather than the part somebody remembered to instrument. A new query added
/// straight onto `conn` is invisible to O85's check and silently weakens it.
pub(crate) fn prepare<'c>(
    conn: &'c Connection,
    sql: &str,
) -> rusqlite::Result<rusqlite::Statement<'c>> {
    #[cfg(test)]
    STATEMENTS.with(|c| c.set(c.get() + 1));
    conn.prepare(sql)
}

/// `Connection::query_row`, counted in test builds. See [`prepare`].
pub(crate) fn query_row<T, P, F>(
    conn: &Connection,
    sql: &str,
    params: P,
    f: F,
) -> rusqlite::Result<T>
where
    P: rusqlite::Params,
    F: FnOnce(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
{
    #[cfg(test)]
    STATEMENTS.with(|c| c.set(c.get() + 1));
    conn.query_row(sql, params, f)
}

/// One series as a grid tile.
///
/// `works`, `editions` and `aligned` are counts **after** the filter, which is
/// why they are computed in SQL: a count over the unfiltered set is the exact
/// bug that filtering in Rust would introduce.
#[derive(Debug, Clone, PartialEq)]
pub struct SeriesCard {
    pub id: i64,
    pub title: String,
    pub works: i64,
    pub editions: i64,
    /// Works with at least one alignment **whose two editions both survive
    /// the filter** — spec C1 §3's `⇄ 3` mark. A series page that lists
    /// volumes without saying which are aligned is a Komga screen with extra
    /// badges; one that counts a pair half of which this reader cannot open
    /// contradicts the work page, which lists that pair to nobody.
    pub aligned: i64,
    pub cover_work: Option<i64>,
    /// The highest `work.id` in the series — spec C1 §5.5's recency proxy.
    ///
    /// The same one `home`'s `added` list already sorts on (`w.id DESC`). A
    /// real `work.created_at` is what would replace it, and a migration for a
    /// sort order is not worth one while every row any scan has produced sorts
    /// identically under both.
    pub added: i64,
    /// Works in this series with no `progress` row for the calling reader on
    /// **any** edition.
    ///
    /// The key has been `(user_id, work_id, edition)` since migration 9, so
    /// "no row" and "no row for the edition they are in" are different
    /// questions; the design mandated the first and the `LEFT JOIN` answers
    /// it — every joined row for a work carries a non-NULL `p.work_id` as
    /// soon as the reader holds one position anywhere in it.
    ///
    /// The `Unread` chip means `unread == works`: nothing here started.
    /// `unread > 0` was the alternative and leaves a 14-volume series in the
    /// chip forever after volume 1.
    pub unread: i64,
    /// Present works in this series (under the listing's library scope) whose
    /// newest position proves the end of that edition under the account's
    /// grant (`finished::finished`). Always `0 <= finished <= works` and
    /// `finished + unread <= works`.
    pub finished: i64,
    /// The work and edition this series' cover is drawn from, chosen as
    /// [`cover_work`] chooses it for the access the listing reads, which a
    /// `library` narrows; `None` when no edition of the series holds a member
    /// that access may see.
    pub cover: Option<CoverTarget>,
    /// The primary author of the series' cover edition, when known.
    pub author: Option<String>,
    /// The SHA-256 digest of a custom cover uploaded for this series, when set.
    pub custom_cover_sha256: Option<String>,
}

/// One edition of one work, as a series page or a work page shows it.
#[derive(Debug, Clone, PartialEq)]
pub struct EditionCard {
    pub key: String,
    pub label: String,
    pub members: i64,
    pub pages: i64,
    /// How many of `members` no longer exist on disk — spec C1 §8's empty
    /// state. See [`missing_by_edition`].
    pub missing: usize,
    /// The `sha256` of the member holding this edition's page 0, or `None` when
    /// none of its members holds a page. See [`page_zero_member`].
    pub page_zero_sha256: Option<String>,
    /// That member's path, whose name says whether its pages are drawn (a
    /// PDF's are), or `None` with `page_zero_sha256`.
    pub page_zero_path: Option<String>,
    /// Whether this edition is a reflowable EPUB, read as text rather than as
    /// pages. Its `pages` then counts text blocks. See [`books_among`].
    pub book: bool,
    /// The primary author declared by this edition's book, when known.
    pub author: Option<String>,
    /// The SHA-256 digest of a custom cover uploaded for this edition, when set.
    pub custom_cover_sha256: Option<String>,
}

/// One work, with only the editions this caller may see.
#[derive(Debug, Clone, PartialEq)]
pub struct WorkCard {
    pub id: i64,
    pub slug: String,
    pub title: String,
    pub volume: Option<f64>,
    /// A range's last volume (`v01-03` ends at 3), `None` for a single volume.
    pub volume_end: Option<f64>,
    /// **Only the editions this caller may see.** Never empty: a work with no
    /// surviving edition is not listed at all.
    pub editions: Vec<EditionCard>,
    /// Whether any alignment of this work has **both** its editions inside the
    /// grant — the same question `WorkDetail::alignments` answers in detail,
    /// asked as one bit.
    pub aligned: bool,
    pub pages: i64,
    /// **The edition this caller's reader will actually open — O84.**
    ///
    /// Not the hub, and the difference is the whole item. `startup.ts` calls
    /// `reading::restore(progress, hub, resolver)`, which opens the *stored
    /// position's* edition when there is one the resolver knows and the hub
    /// otherwise; `api.ts::getProgress` takes the head of a newest-first list,
    /// because a position became per-edition in migration 9. So the edition
    /// that opens is the caller's newest position **if the grant still shows
    /// it**, and `work.hub` in every other case — a progress row naming an
    /// edition this caller cannot see is one `resolver.slotCount` answers
    /// `undefined` for, which is exactly `restore`'s hub fallback.
    ///
    /// **This is what makes `WorkCard` per-caller.** A work whose hub has lost
    /// its files while a sibling has not is readable for one reader and not
    /// for another, so no user-independent field can answer it. Withholding on
    /// the *hub* alone was the cheaper answer and drops a work out of
    /// `Library.tsx`'s Continue strip while its reader is part-way through the
    /// intact sibling — O62's over-withholding, in a narrower form.
    ///
    /// Always a key of one of `editions` while the grant shows the hub. See
    /// [`opens_by_work`].
    pub opens: String,
    /// Whether the calling reader holds no `progress` row on this work in
    /// **any** edition: [`SeriesCard::unread`]'s question asked of one work,
    /// so the `Unread` chip can ask it of a work in no series.
    pub unread: bool,
    /// Whether the calling reader's newest position on this work proves the
    /// end of that edition under the account's grant (`finished::finished`).
    pub finished: bool,
    /// The primary author of the `opens` edition (falling back to the first
    /// edition with an author), when known.
    pub author: Option<String>,
    /// The SHA-256 digest of a custom cover uploaded for this work, when set.
    pub custom_cover_sha256: Option<String>,
    /// The latest mark-as-unread clear id recorded for this user and work, when any.
    pub cleared: Option<String>,
    /// Where the caller's reader stands in a work it has read part of, in the
    /// edition `opens` names (O132). `None` for an unread or finished work,
    /// where the newest position is in an edition this card does not open, or
    /// where `finished::places` gives none: a position in a member the account
    /// does not see or past the edition's end, a book with no usable block
    /// offsets, or members of mixed or unconfirmed formats.
    pub place: Option<Place>,
    /// The comic issue it is, `None` for any other work and for one with a
    /// volume, which a person gives an issue.
    pub issue: Option<IssueCard>,
    /// [`IssueCard::track`] for a book that is no issue: one with no number in a
    /// directory in reading order. `None` for any other work, and for an issue.
    pub issue_track: Option<i64>,
}

/// A comic issue as the browse screens name it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IssueCard {
    /// Its number as shown: `236`, `23.1`, `24A` or `-1`.
    pub number: String,
    /// The title in its file's name, without the number.
    pub title: String,
    /// The issues of its series that Continue takes as one run, 0 the main one
    /// ([`crate::derive::issues::settle`]). `None` for one in no series.
    pub track: Option<i64>,
    /// What stands for the number under its cover, `#236`: `None` where its
    /// series' issues have several titles, which the work's title tells apart.
    pub tag: Option<String>,
}

/// A part-read work's place as its reader shows it (O132).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Place {
    /// The page the reader shows there, from 1: a comic's page in the
    /// account's numbering, or a book's block.
    pub page: u32,
    /// How far through, rounded to a whole percent as the reader rounds it.
    pub percent: u8,
}

/// One edition pair's alignment, as §3's panel shows it.
///
/// **One row per pair, never a scalar on the work.** A work with three
/// editions has no single verdict, and picking one pair's would repeat §5.1's
/// `work.root_id` mistake somewhere new: a field with nothing true to hold that
/// a screen then presents as fact.
#[derive(Debug, Clone, PartialEq)]
pub struct AlignmentCard {
    pub from: String,
    pub to: String,
    pub verdict: Option<String>,
    pub slots: Option<i64>,
    pub paired: Option<i64>,
}

/// One work with its alignment detail — what `/api/library/works/{slug}`
/// answers and **what no list route carries**.
///
/// `works_of` answers a whole listing's editions in two statements since O85,
/// and an `alignments_of` per row would put back exactly the N+1 that fix
/// removed. §3's panel opens one work at a time, so this is the route that
/// fills it.
#[derive(Debug, Clone, PartialEq)]
pub struct WorkDetail {
    pub card: WorkCard,
    pub alignments: Vec<AlignmentCard>,
    /// The series this work is filed in, which the reader links to; `None`
    /// for an unfiled work, which has no series page (spec C1 §5.4).
    pub series: Option<SeriesRef>,
}

/// A series as a work names it: what a link to its page needs.
#[derive(Debug, Clone, PartialEq)]
pub struct SeriesRef {
    pub id: i64,
    /// The display title, as the grid shows it.
    pub title: String,
}

/// One hit's target in [`SearchResults::order`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SearchHitRef {
    Series(i64),
    Unfiled(String),
}

/// A grid, or a search over one: series, and the works that belong to none.
///
/// **Spec C1 §5.4.** A book standing alone has no series, nor has a
/// hand-imported work (`import` never writes `series_id`), so no series-joined
/// query can see either. Both the grid and search carry the same shape so one
/// component renders either.
#[derive(Debug, Clone, PartialEq)]
pub struct SearchResults {
    pub series: Vec<SeriesCard>,
    pub unfiled: Vec<WorkCard>,
    pub order: Vec<SearchHitRef>,
}

/// The three lists the library screen opens on, for one reader ([`home`]).
#[derive(Debug, Clone, PartialEq)]
pub struct Home {
    /// Works the reader holds a position on and has not finished, and each
    /// series' next volume after a finished one, newest first.
    pub continuing: Vec<WorkCard>,
    /// By work id, one for each card of `continuing`.
    pub continued: HashMap<i64, Continued>,
    /// The reader's latest saved progress time, in UTC to the second, for
    /// each started work in `continuing` with a readable time.
    pub continuing_times: BTreeMap<i64, String>,
    pub added: Vec<WorkCard>,
    /// Works whose newest position has current evidence of the end visible
    /// under the account's grant. Newest read first.
    pub read: Vec<WorkCard>,
}

/// What a card of [`Home::continuing`] has there and on no other list.
#[derive(Debug, Clone, PartialEq)]
pub struct Continued {
    /// `None` for a work in no series.
    pub series_id: Option<i64>,
    /// What `continuing` is sorted by, as SQLite's `datetime()` writes it, in
    /// UTC. Empty where no time can be read.
    pub at: String,
}

/// What each home list returns at most.
///
/// Not a parameter, because no caller has a reason to differ and a cap the
/// caller chooses is a cap the caller forgets. Spec C1 §7 declines
/// virtualisation, so this bounds the three *recency* lists rather than
/// the grid.
///
/// The iOS app takes a `continuing` list of this length for one that was cut
/// off (`serverListLength` in `ServerContinueStore.swift`), so change both.
const LIST_CAP: i64 = 20;

/// The `AND` clause that restricts an edition to the caller's access (see
/// [`Access::grant_clause`]).
///
/// Built as a string because the number of parameters varies with the grant,
/// which a prepared statement cannot express otherwise. The values are `i64`
/// directory ids read from the store, a grant's or a library's (see
/// [`library_scope`]), never caller text, so there is nothing here to inject;
/// the placeholders are still generated rather than the values interpolated,
/// so that stays true if the source ever changes.
///
/// `rm`, not `m`: two callers below already have a `member m` in scope, and an
/// inner alias that shadows an outer one is legal SQL, correct here, and one
/// edit away from silently meaning the other thing.
pub(crate) fn root_clause(access: &Access) -> String {
    root_clause_for("e", access)
}

/// Whether a series contains a nonmissing work with a visible edition.
///
/// # Errors
///
/// Returns an error if the query fails.
pub fn visible_series_exists(
    conn: &Connection,
    access: &Access,
    id: i64,
) -> rusqlite::Result<bool> {
    Ok(matching_visible_work(conn, access, "w.series_id = ?", &id)?.is_some())
}

/// Resolve the work ID of a visible, nonmissing standalone work from its slug.
///
/// # Errors
///
/// Returns an error if the query fails.
pub fn visible_standalone_by_slug(
    conn: &Connection,
    access: &Access,
    slug: &str,
) -> rusqlite::Result<Option<i64>> {
    Ok(
        matching_visible_work(conn, access, "w.series_id IS NULL AND w.slug = ?", &slug)?
            .map(|(id, _)| id),
    )
}

/// Resolve the slug of a visible, nonmissing standalone work from its work ID.
///
/// # Errors
///
/// Returns an error if the query fails.
pub fn visible_standalone_slug(
    conn: &Connection,
    access: &Access,
    id: i64,
) -> rusqlite::Result<Option<String>> {
    Ok(
        matching_visible_work(conn, access, "w.series_id IS NULL AND w.id = ?", &id)?
            .map(|(_, slug)| slug),
    )
}

fn matching_visible_work(
    conn: &Connection,
    access: &Access,
    predicate: &str,
    target: &dyn rusqlite::ToSql,
) -> rusqlite::Result<Option<(i64, String)>> {
    let clause = root_clause(access);
    let sql = format!(
        "SELECT w.id, w.slug
           FROM work w
          WHERE {predicate} AND w.missing_since IS NULL
            AND EXISTS (SELECT 1 FROM edition e WHERE e.work_id = w.id{clause})
          LIMIT 1"
    );
    let bound = access.bound().iter().map(|id| id as &dyn rusqlite::ToSql);
    let params = params_from_iter(std::iter::once(target).chain(bound));
    query_row(conn, &sql, params, |row| Ok((row.get(0)?, row.get(1)?))).optional()
}

/// [`root_clause`], against an edition alias the caller names.
///
/// **The alias is a parameter because [`aligned_clause`] restricts two
/// *different* editions inside one subquery** — an alignment's two sides — and
/// the alternative is calling both of them `e`. That compiles, binds and runs:
/// an inner alias shadows the outer one, which is exactly the hazard
/// [`member_clause`]'s doc names, and here it would be invisible, since the
/// clause would still restrict *an* edition, just not always the intended one.
///
/// `alias` is a literal at every call site, never caller text — the same rule
/// the `predicate` and `order` fragments below follow.
fn root_clause_for(alias: &str, access: &Access) -> String {
    access.grant_clause(|holes| {
        format!(
            "EXISTS (SELECT 1 FROM member rm WHERE rm.edition_id = {alias}.id AND {})",
            member_under("rm", holes)
        )
    })
}

/// The `AND` keeping edition `alias` only when the caller sees every member of
/// it, so it is sent whole: [`member_clause_for`]'s rule, negated. An
/// alignment's runs, `slots` and `paired` count both its editions in full, so
/// one touching an edition the account sees narrowed tells it the hidden
/// members' size; the work document leaves those out (`View::build` in
/// `taiyaku-serve`), and [`pair_clause`] reads this to leave out the same.
/// Nothing for `Access::Every`, which sees every edition whole.
fn whole_clause_for(alias: &str, access: &Access) -> String {
    access.grant_clause(|holes| {
        format!(
            "NOT EXISTS (SELECT 1 FROM member hm WHERE hm.edition_id = {alias}.id AND NOT {})",
            member_under("hm", holes)
        )
    })
}

/// `?,?,?` for an `IN` list of `n` values.
///
/// One place to read the rule the module header states, that every placeholder
/// here is anonymous. [`Access::grant_clause`] writes its holes here too, for
/// the same reason.
pub(crate) fn holes(n: usize) -> String {
    std::iter::repeat_n("?", n).collect::<Vec<_>>().join(",")
}

/// The `AND` restricting a joined `member m` to the caller's roots.
///
/// **Distinct from [`root_clause`].** `root_clause` decides whether an
/// *edition* survives; this decides which of its *members* are counted.
/// Without it, the edition listing's `LEFT JOIN member m` would count every
/// member of a surviving edition, so a reader granted one root would see member
/// and page counts covering roots they cannot see.
///
/// Reachable in the *default* configuration rather than in a corner: two roots
/// added with `library scan --add` carry no `edition_key`, both fall back to
/// `raw`, and one edition then holds both roots' chapters or a volume's parts.
fn member_clause(access: &Access) -> String {
    member_clause_for("m", access)
}

/// [`member_clause`], against a member alias the caller names, so
/// [`page_zero_member`] reads it rather than spelling it again. `alias` is a
/// literal at every call site.
fn member_clause_for(alias: &str, access: &Access) -> String {
    access.grant_clause(|holes| member_under(alias, holes))
}

/// Whether member `alias` has a `member_root` row naming one of the `holes`
/// directories that holds it (`held_by`) or whose walk reaches its path:
/// the one rule for which members an account sees (spec §3.8), read by every
/// grant clause here, [`held_in`] and `taiyaku-serve`'s metadata lookups. A
/// removal can hand a member with no entry to a directory whose patterns keep
/// its walk off the file, outside that directory's grant (the owner's ruling
/// "Narrow the grant", O91). The entries are asked first, so the patterns are
/// read only for a row with none. `alias` is a literal.
#[must_use]
pub fn member_under(alias: &str, holes: &str) -> String {
    format!(
        "EXISTS (SELECT 1 FROM member_root mr JOIN root r ON r.id = mr.root_id \
         WHERE mr.member_id = {alias}.id AND mr.root_id IN ({holes}) \
           AND ({} OR {WALK_REACHES}(r.path, r.exclude_globs, {alias}.path)))",
        held_by(alias, "mr")
    )
}

/// Whether the directory of `member_root` row `row` holds member `member`: an
/// entry there of its digest, or one at its path the walk did not find empty,
/// whatever its digest (the owner's "Path counts too", O91). So a file replaced
/// in place holds its work, a folder the walk found emptied does not, and a file
/// whose pages the walk did not count, as for any format but zip, does. The one
/// "held" [`member_under`] and `derive::mark_missing` read. The prefix is
/// compared by `substr` up to a `'/'`, never `LIKE` (`_` and `%` occur in
/// names). Both aliases are literals; `he` and `hr` shadow none of a caller's.
pub(crate) fn held_by(member: &str, row: &str) -> String {
    format!(
        "(EXISTS (SELECT 1 FROM scan_entry he \
                   WHERE he.root_id = {row}.root_id AND he.sha256 = {member}.sha256) \
          OR EXISTS (SELECT 1 FROM root hr JOIN scan_entry he ON he.root_id = hr.id \
                      WHERE hr.id = {row}.root_id \
                        AND substr({member}.path, 1, length(hr.path) + 1) = hr.path || '/' \
                        AND he.rel_path = substr({member}.path, length(hr.path) + 2) \
                        AND coalesce(he.pages, 1) > 0))"
    )
}

/// The SQL name of the function [`register_walk_reaches`] adds.
const WALK_REACHES: &str = "walk_reaches";

/// How many pattern texts one connection keeps compiled before it starts
/// over: a text is added per pattern edit, and a store has a few directories.
const COMPILED_PATTERNS: usize = 64;

/// Add `walk_reaches(directory, patterns, path)` to `conn`: whether the walk
/// of the directory at `directory`, excluding `patterns`, reaches a member at
/// `path`, asked as `scan::Excluder::reaches_member` asks it. A path not under
/// the directory is a copy's, whose own path the store does not keep, and is
/// answered true, so such a row counts as it always did.
///
/// **On every connection [`crate::Library`] opens**, since [`member_under`]
/// names it and a statement naming an unknown function fails to prepare.
/// Each connection compiles a pattern text once, not per row or request.
pub(crate) fn register_walk_reaches(conn: &Connection) -> rusqlite::Result<()> {
    let compiled: std::sync::Mutex<HashMap<String, crate::scan::Excluder>> =
        std::sync::Mutex::new(HashMap::new());
    conn.create_scalar_function(
        WALK_REACHES,
        3,
        rusqlite::functions::FunctionFlags::SQLITE_UTF8
            | rusqlite::functions::FunctionFlags::SQLITE_DETERMINISTIC,
        move |ctx| {
            let directory: String = ctx.get(0)?;
            let patterns: String = ctx.get::<Option<String>>(1)?.unwrap_or_default();
            let path: String = ctx.get(2)?;
            let Some(rel) = crate::reach::nested_in(
                std::path::Path::new(&path),
                std::path::Path::new(&directory),
            ) else {
                return Ok(true);
            };
            let mut compiled = compiled
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if compiled.len() >= COMPILED_PATTERNS && !compiled.contains_key(&patterns) {
                compiled.clear();
            }
            let excluder = compiled
                .entry(patterns)
                .or_insert_with_key(|text| crate::scan::Excluder::build(Some(text)));
            Ok(excluder.reaches_member(&rel))
        },
    )
}

/// One library a listing is narrowed to: its name, and the directories it
/// reaches that the caller's access allows.
#[derive(Debug, Clone, PartialEq)]
pub struct LibraryScope {
    pub id: i64,
    pub name: String,
    /// Never empty: see [`library_scope`].
    pub dirs: Vec<i64>,
}

impl LibraryScope {
    /// The access a listing narrowed to this library reads: these directories
    /// and this library alone.
    ///
    /// **The directories as they are, never reached from again.** Reach does
    /// not chain: `/m/kids/tiny` is asked of `/m` directly, so reaching from
    /// `/m/kids` once more could add a directory `/m`'s own patterns leave out.
    #[must_use]
    pub fn access(&self) -> Access {
        Access::Only {
            roots: self.dirs.clone(),
            libraries: vec![self.id],
        }
    }
}

/// The directories `library` reaches ([`crate::reach::of_libraries`]) that this
/// caller may read, with the library's name.
///
/// **`None` unless the caller was granted `library`**, so its page and name
/// reach only the accounts granted it, and **`None` when no directory is
/// left** or the library does not exist: never a scope with no directories,
/// so "nothing to list" has one answer, which the listings return early on
/// and the OPDS library feed answers with a 404.
///
/// # Errors
///
/// Returns an error if a query fails.
pub fn library_scope(
    conn: &Connection,
    access: &Access,
    library: i64,
) -> Result<Option<LibraryScope>, String> {
    if !access.grants(library) {
        return Ok(None);
    }
    let Some(name) = crate::libraries::name_of(conn, library)? else {
        return Ok(None);
    };
    let roots = crate::scan::roots(conn)?;
    let dirs: Vec<i64> = crate::reach::of_libraries(&roots, &[library])
        .into_iter()
        .filter(|id| access.allows(*id))
        .collect();
    Ok((!dirs.is_empty()).then_some(LibraryScope {
        id: library,
        name,
        dirs,
    }))
}

/// What a listing is narrowed to: all the caller sees, one library, or one of
/// `owner`'s groups.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Scope {
    All,
    Library(i64),
    Group { owner: i64, id: i64 },
}

/// `None` lists all the caller sees and `Some(id)` one library, so a caller
/// that narrows by library alone passes its `Option` as it is.
impl From<Option<i64>> for Scope {
    fn from(library: Option<i64>) -> Self {
        library.map_or(Scope::All, Scope::Library)
    }
}

/// One of an account's groups a listing is narrowed to: the libraries in it
/// with a [`library_scope`], and the directories they reach together.
#[derive(Debug, Clone, PartialEq)]
pub struct GroupScope {
    pub id: i64,
    /// Ascending, without repeats.
    pub libraries: Vec<i64>,
    /// Ascending, without repeats, and never empty: see [`group_scope`].
    pub dirs: Vec<i64>,
}

impl GroupScope {
    /// The access a listing narrowed to this group reads, as
    /// [`LibraryScope::access`] is for one library: one access over every
    /// directory, so a series in two of the group's libraries is listed once.
    #[must_use]
    pub fn access(&self) -> Access {
        Access::Only {
            roots: self.dirs.clone(),
            libraries: self.libraries.clone(),
        }
    }
}

/// `owner`'s group `group` as a listing narrows to it: the union of
/// [`library_scope`] over its libraries (the spec's "A group's scope"), so a
/// library in it this caller was not granted adds nothing, even where the
/// grant reaches that library's directories through another.
///
/// **`None` for a group `owner` does not have**, whether or not another
/// account has a group of that id, **and for one where no library has a
/// scope**: never a scope with no directories, as [`library_scope`] answers.
///
/// # Errors
///
/// Returns an error if a query fails.
pub fn group_scope(
    conn: &Connection,
    access: &Access,
    owner: i64,
    group: i64,
) -> Result<Option<GroupScope>, String> {
    let Some(members) = crate::arrangement::group_libraries(conn, owner, group)? else {
        return Ok(None);
    };
    let mut libraries = BTreeSet::new();
    let mut dirs = BTreeSet::new();
    for library in members {
        if let Some(scope) = library_scope(conn, access, library)? {
            libraries.insert(scope.id);
            dirs.extend(scope.dirs);
        }
    }
    Ok((!dirs.is_empty()).then(|| GroupScope {
        id: group,
        libraries: libraries.into_iter().collect(),
        dirs: dirs.into_iter().collect(),
    }))
}

/// The access a listing reads: the caller's, or the scope's
/// ([`LibraryScope::access`], [`GroupScope::access`]). `None` means there
/// is nothing to list.
fn narrowed(conn: &Connection, access: &Access, scope: Scope) -> Result<Option<Access>, String> {
    match scope {
        Scope::All => Ok(Some(access.clone())),
        Scope::Library(id) => Ok(library_scope(conn, access, id)?.map(|scope| scope.access())),
        Scope::Group { owner, id } => {
            Ok(group_scope(conn, access, owner, id)?.map(|group| group.access()))
        }
    }
}

const PRESENT_WORK: &str = "w.missing_since IS NULL";

fn listed_editions(access: &Access) -> String {
    format!("JOIN edition e ON e.work_id = w.id{}", root_clause(access))
}

/// The two `AND EXISTS` halves that keep an alignment row `a` only when
/// **both** of the editions it names survive `access`'s filter and `account`
/// sees both whole ([`whole_clause_for`]).
///
/// **One definition, read by both questions the `alignment` table answers**,
/// because two definitions can disagree: with an `en`↔`raw` pair and a grant of
/// `en` alone, a count without this filter would draw `⇄ 1` and report
/// `aligned: true` while the alignment list, which has it, is empty. The same
/// screen would contradict itself, so [`aligned_clause`] and `alignments_of`
/// read one clause.
///
/// A listing narrowed to one library reaches both sides through `access`, only
/// the directories it reaches ([`library_scope`]), so a pair half of which is
/// under a directory it does not reach is counted by nobody.
/// `account` is the caller's grant, as for [`page_zero_member`]: what it opens.
///
/// `fe` and `te`: see [`root_clause_for`]. It binds [`pair_bound`]'s values.
fn pair_clause(access: &Access, account: &Access) -> String {
    let from = format!(
        "{}{}",
        root_clause_for("fe", access),
        whole_clause_for("fe", account)
    );
    let to = format!(
        "{}{}",
        root_clause_for("te", access),
        whole_clause_for("te", account)
    );
    format!(
        "EXISTS (SELECT 1 FROM edition fe \
                  WHERE fe.work_id = a.work_id AND fe.key = a.from_key{from}) \
         AND EXISTS (SELECT 1 FROM edition te \
                  WHERE te.work_id = a.work_id AND te.key = a.to_key{to})"
    )
}

/// The values [`pair_clause`] binds, in hole order: for the from side and then
/// the to side, `access`'s directories and then `account`'s.
fn pair_bound<'a>(access: &'a Access, account: &'a Access) -> impl Iterator<Item = i64> + 'a {
    let side = || access.bound().iter().chain(account.bound()).copied();
    side().chain(side())
}

/// Whether work `w` carries an alignment this caller may see, as an expression.
///
/// **A count after the filter.** Without [`pair_clause`], `EXISTS (SELECT 1
/// FROM alignment a WHERE a.work_id = w.id)` asks nothing about roots, so it
/// would count the *unfiltered* alignment set, the exact number the module
/// header says filtering in Rust would produce.
///
/// Requires `w` in scope, and contributes [`pair_bound`]'s values. The
/// correlation `a.work_id = w.id` is written first so those values still bind
/// ahead of whatever the caller's own statement carries.
pub(crate) fn aligned_clause(access: &Access, account: &Access) -> String {
    let pair = pair_clause(access, account);
    format!("EXISTS (SELECT 1 FROM alignment a WHERE a.work_id = w.id AND {pair})")
}

/// The id of series `s`'s cover edition for this caller, as a scalar subquery:
/// NULL when no edition of the series holds a member the caller may see.
///
/// [`series`] and [`cover_target`] share this order so the grid and `307`
/// agree for one grant. Among editions with a visible member, the hand-set
/// work ranks first, then editions with art: a custom cover or a first paged
/// visible member that is not a known-coverless EPUB, then regular volumes
/// before chapter entries and between-volume works, then [`SERIES_ORDER`].
///
/// Within the work, an edition holding no chapter comes before key order, so
/// a chapter joined to a volume by name never stands for the volume's own
/// file (Delivery 3). The derive writes one `copy_chapter` to every member of
/// an edition, so any member answers for it, whatever the grant.
///
/// Requires `s` in scope without `cs`, `w`, `e`, or `m`, and binds
/// [`cover_edition_bound`]'s two groups. The `ORDER BY` reads its own
/// `series cs`: SQLite 3.40 fails with `no such column` on an outer column there.
fn cover_edition(access: &Access) -> String {
    let joined = member_clause(access);
    let fm_scan = member_scan_for("fm", "fr", "fse");
    let fm_seen = member_clause_for("fm", access);
    let coverless = known_coverless_epub("fse");
    format!(
        "(SELECT e.id FROM series cs
           JOIN work w ON w.series_id = cs.id AND w.missing_since IS NULL
           JOIN edition e ON e.work_id = w.id
          WHERE cs.id = s.id
            AND EXISTS (SELECT 1 FROM member m WHERE m.edition_id = e.id{joined})
          ORDER BY (w.id IS cs.cover_work_id) DESC,
                   CASE
                       WHEN e.custom_cover_sha256 IS NOT NULL
                         OR w.custom_cover_sha256 IS NOT NULL THEN 0
                       ELSE COALESCE((SELECT {coverless}
                                        FROM member fm
                                        {fm_scan}
                                       WHERE fm.edition_id = e.id AND fm.pages > 0{fm_seen}
                                       ORDER BY fm.ordinal
                                        LIMIT 1), 1)
                   END,
                   (w.chapter_entry = 1 OR w.between_volume IS NOT NULL),
                   {SERIES_ORDER},
                   EXISTS (SELECT 1 FROM member cm
                            WHERE cm.edition_id = e.id AND cm.copy_chapter = 1),
                   e.key
          LIMIT 1)"
    )
}

/// The root ids bound by [`cover_edition`], in text order.
fn cover_edition_bound(access: &Access) -> impl Iterator<Item = i64> + '_ {
    access.bound().iter().chain(access.bound()).copied()
}

/// The `sha256` and path of `alias`'s page 0 member under `account` as two
/// scalar subqueries: NULL if none has pages or it is a known-coverless
/// EPUB (`(edition_id, ordinal)` is unique, so both name one member).
///
/// Page routes narrow to `account`'s members (spec §3.8) and take page 0
/// from the first with pages; otherwise the version read would name bytes the
/// route does not send and serve without `COVER_CACHE_CONTROL`. `account` is
/// the caller's grant, never a listing's library, which the route ignores.
fn page_zero_member(alias: &str, account: &Access) -> String {
    // `member_clause`'s rule: `Access::Every` adds no SQL, any other one
    // `Access::bound` group, here one per column. `pm`, not `m`:
    // `editions_by_work` has a `member m` in scope (see `root_clause`).
    // `alias` is always a literal.
    let scan = member_scan_for("pm", "pr", "pse");
    let coverless = known_coverless_epub("pse");
    let seen = member_clause_for("pm", account);
    let column = |name: &str| {
        format!(
            "(SELECT CASE WHEN {coverless} THEN NULL ELSE pm.{name} END
                FROM member pm
                {scan}
               WHERE pm.edition_id = {alias}.id AND pm.pages > 0{seen}
               ORDER BY pm.ordinal LIMIT 1)"
        )
    };
    format!("{}, {}", column("sha256"), column("path"))
}

/// The first non-null `scan_entry.author` on edition `alias`'s visible members
/// under `account`, in ordinal order. Contributes one `account.bound()` group.
fn edition_author(alias: &str, account: &Access) -> String {
    let scan = member_scan_for("am", "ar", "ase");
    let seen = member_clause_for("am", account);
    format!(
        "(SELECT ase.author
            FROM member am
            {scan}
           WHERE am.edition_id = {alias}.id AND ase.author IS NOT NULL{seen}
           ORDER BY am.ordinal
           LIMIT 1)"
    )
}

/// A series' display title, the rule [`series`] documents, over `series s`
/// left-joined to `series_title st` and grouped by `s.id`. The series cards
/// ([`series_cards`]: the grid, a series page and search's hits) and the work
/// answer ([`filed_in`]) read this one expression, so the reader's link to a
/// series and the page it leads to cannot show two titles.
const SERIES_TITLE: &str = "COALESCE(MAX(CASE WHEN st.is_primary = 1 THEN st.title END),
                                    (SELECT title FROM series_title WHERE series_id = s.id
                                      ORDER BY rowid LIMIT 1),
                                    s.sort_title)";

/// Every series this caller may see, with its counts, in numeric title order.
///
/// `is_primary` picks the display title; `series_title` holds several names per
/// series so the romaji, the native title and the English one all find the same
/// shelf. A series with no primary title shows the first title it holds, in
/// `rowid` order — the order `librarydoc::set_series_titles` writes a list in —
/// and only then `sort_title`, which is NOT NULL, so every series has a title to
/// show. **Not `sort_title` second — O114.** That column is the scan's key and
/// a correction leaves it alone, so a list sent with no primary would show text
/// the correction may have removed.
///
/// `scope` narrows the listing to the directories a library or group reaches
/// and the grant allows ([`library_scope`], [`group_scope`]); one with none
/// left, or that does not exist, lists nothing.
///
/// # Errors
///
/// Returns an error if the query fails.
pub fn series(
    conn: &Connection,
    access: &Access,
    user_id: i64,
    scope: impl Into<Scope>,
) -> Result<Vec<SeriesCard>, String> {
    let _snapshot =
        crate::one_snapshot(conn).map_err(|e| format!("starting a read of series: {e}"))?;
    let Some(listed) = narrowed(conn, access, scope.into())? else {
        return Ok(Vec::new());
    };
    series_cards(conn, &listed, access, user_id, None, None)
}

/// [`series`] over the directories `access` lists, each cover versioned as
/// `account` is served it (see [`page_zero_member`]).
///
/// [`taiyaku_read::digit_run_cmp`] reads each digit run independently so
/// `Vol 1.5` comes before `Vol 1.10` in the grid and search results.
/// Stable sorting lets the query decide ties (`Cover` and `cover`, `v02` and `v2`).
/// `hits` optionally restricts the listing to a JSON array of matching ids.
/// `precomputed_done` lets callers sharing a snapshot skip a second
/// [`crate::finished::finished`] pass.
fn series_cards(
    conn: &Connection,
    access: &Access,
    account: &Access,
    user_id: i64,
    hits: Option<&str>,
    precomputed_done: Option<&HashSet<i64>>,
) -> Result<Vec<SeriesCard>, String> {
    let aligned = aligned_clause(access, account);
    let editions = listed_editions(access);
    let cover = cover_edition(access);
    let page = page_zero_member("ce", account);
    let author = edition_author("ce", account);
    let filter = if hits.is_some() {
        "WHERE s.id IN (SELECT value FROM json_each(?))"
    } else {
        ""
    };
    // Placeholders bind in text order, all anonymous — `account`'s directory
    // list twice for `{page}`, once for `{author}`, the `aligned` count's,
    // the listed one, `user_id`, optional `hits`, and `cover_edition_bound`:
    //
    //   0. the cover's two `{page}` columns and `{author}`, first in the outer `SELECT` list;
    //   1. the `aligned` count's [`pair_bound`], in the inner `SELECT` list;
    //   2. the edition join's `{clause}`;
    //   3. `user_id`, in the progress join below;
    //   4. `hits` when searching, then `{cover}` joined to each grouped row `g`.
    //
    // The cover is joined outside the grouping, so its subquery runs once per
    // series rather than once per joined work, edition, position and title, and
    // the `w`, `e` and `m` it names shadow none of the grouping's (see
    // `root_clause` on why a shadowed alias is avoided).
    //
    // The progress join sits *after* the edition join: as a `SELECT`-list
    // subquery its parameter would bind ahead of every group above, and the
    // filters' own parameters are the only thing allowed in front of it —
    // which is also why `aligned` and the cover may sit where they do.
    //
    // **`aligned` is an `EXISTS` rather than a `LEFT JOIN alignment a`.** The
    // join could carry the same restriction in its `ON`, but it would sit below
    // the progress join, so its roots would bind *after* `user_id`; and it
    // would multiply every grouped row by the number of alignments, which only
    // `COUNT(DISTINCT …)` everywhere else would hide.
    let sql = format!(
        "SELECT g.id, g.title, g.works, g.editions, g.aligned, s.cover_work_id, g.added,
                g.unread, cw.id, cw.slug, ce.key, {page},
                cw.custom_cover_sha256, ce.custom_cover_sha256, {author}, s.custom_cover_sha256
           FROM (SELECT s.id AS id,
                        {SERIES_TITLE} AS title,
                        COUNT(DISTINCT w.id) AS works,
                        COUNT(DISTINCT e.id) AS editions,
                        COUNT(DISTINCT CASE WHEN {aligned} THEN w.id END) AS aligned,
                        MAX(w.id) AS added,
                        COUNT(DISTINCT CASE WHEN p.work_id IS NULL THEN w.id END) AS unread
                   FROM series s
                   JOIN work w ON w.series_id = s.id AND {PRESENT_WORK}
                   {editions}
                   LEFT JOIN progress p ON p.work_id = w.id AND p.user_id = ?
                   LEFT JOIN series_title st ON st.series_id = s.id
                   {filter}
                  GROUP BY s.id) g
           JOIN series s ON s.id = g.id
           LEFT JOIN edition ce ON ce.id = {cover}
           LEFT JOIN work cw ON cw.id = ce.work_id
          ORDER BY 2 COLLATE NOCASE"
    );
    let mut params_before_filter: Vec<i64> = account.bound().to_vec();
    params_before_filter.extend(account.bound().iter().copied());
    params_before_filter.extend(account.bound().iter().copied());
    params_before_filter.extend(pair_bound(access, account));
    params_before_filter.extend(access.bound().iter().copied());
    params_before_filter.push(user_id);
    let cover_roots: Vec<i64> = cover_edition_bound(access).collect();
    let params = params_before_filter
        .iter()
        .map(|r| r as &dyn rusqlite::ToSql)
        .chain(hits.as_ref().map(|ids| ids as &dyn rusqlite::ToSql))
        .chain(cover_roots.iter().map(|r| r as &dyn rusqlite::ToSql));

    let mut stmt = prepare(conn, &sql).map_err(|e| format!("preparing the series listing: {e}"))?;
    let rows = stmt
        .query_map(params_from_iter(params), |row| {
            Ok(SeriesCard {
                id: row.get(0)?,
                title: row.get(1)?,
                works: row.get(2)?,
                editions: row.get(3)?,
                aligned: row.get(4)?,
                cover_work: row.get(5)?,
                added: row.get(6)?,
                unread: row.get(7)?,
                finished: 0,
                cover: cover_at(row, 8)?,
                author: row.get(15)?,
                custom_cover_sha256: row.get(16)?,
            })
        })
        .map_err(|e| format!("listing series: {e}"))?;
    let mut cards = rows
        .collect::<rusqlite::Result<Vec<SeriesCard>>>()
        .map_err(|e| format!("reading series: {e}"))?;
    if !cards.is_empty() {
        let finished_counts = if let Some(done) = precomputed_done {
            finished_by_series(conn, access, done)?
        } else {
            let newest = crate::finished::newest_positions(conn, user_id)?;
            let done = crate::finished::finished(conn, account, &newest)?;
            finished_by_series(conn, access, &done)?
        };
        for card in &mut cards {
            card.finished = finished_counts.get(&card.id).copied().unwrap_or(0);
        }
    }
    cards.sort_by(|a, b| taiyaku_read::digit_run_cmp(&a.title, &b.title));
    Ok(cards)
}

/// Counts visible non-missing works in `done` per series under `access`.
///
/// Uses one `json_each(?)` grouped query (skipped when `done` is empty) so
/// `series` stays O(1) in statements (O85) and stays under SQLite's parameter
/// limit.
fn finished_by_series(
    conn: &Connection,
    access: &Access,
    done: &HashSet<i64>,
) -> Result<HashMap<i64, i64>, String> {
    if done.is_empty() {
        return Ok(HashMap::new());
    }
    let editions = listed_editions(access);
    let ids: Vec<i64> = done.iter().copied().collect();
    let wanted =
        serde_json::to_string(&ids).map_err(|e| format!("encoding finished work ids: {e}"))?;
    let sql = format!(
        "SELECT w.series_id, COUNT(DISTINCT w.id)
           FROM work w
           {editions}
          WHERE w.series_id IS NOT NULL
            AND {PRESENT_WORK}
            AND w.id IN (SELECT value FROM json_each(?))
          GROUP BY w.series_id"
    );
    let mut params: Vec<&dyn rusqlite::ToSql> = access
        .bound()
        .iter()
        .map(|r| r as &dyn rusqlite::ToSql)
        .collect();
    params.push(&wanted);
    let mut stmt =
        prepare(conn, &sql).map_err(|e| format!("preparing the finished series counts: {e}"))?;
    let rows = stmt
        .query_map(params.as_slice(), |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?))
        })
        .map_err(|e| format!("counting finished works per series: {e}"))?;
    rows.collect::<rusqlite::Result<HashMap<i64, i64>>>()
        .map_err(|e| format!("reading finished works per series: {e}"))
}

/// Every edition of every work in `work_ids`, keyed by work id, in key order.
///
/// **One statement for the whole set, and one more for every edition's
/// `missing` — O85.**
///
/// A work whose editions the grant wholly hides has **no key in the map**
/// rather than an empty vector, which is [`visible_editions`]' rule for the same
/// question and keeps `WorkCard::editions`' "never empty" contract readable at
/// the one place that fills it.
///
/// The id set binds as JSON so even a listing with more hits than SQLite has
/// parameters needs only one placeholder.
///
/// Placeholders bind in text order, anonymous: `account`'s roots for page 0
/// (twice) and the member join, `access`'s for `EXISTS`, then `work_ids`.
fn editions_by_work(
    conn: &Connection,
    access: &Access,
    account: &Access,
    work_ids: &[i64],
) -> Result<HashMap<i64, Vec<EditionCard>>, String> {
    if work_ids.is_empty() {
        return Ok(HashMap::new());
    }
    // `access` lists the editions and `account` counts them: the reader and
    // the download serve an edition by the account's own grant, so a cell or
    // download label counting a `?library=` listing's share would promise
    // fewer pages than they give (spec §3.6, decision 15).
    let joined = member_clause(account);
    let clause = root_clause(access);
    let wanted = serde_json::to_string(work_ids).map_err(|e| format!("encoding work ids: {e}"))?;
    let page = page_zero_member("e", account);
    let sql = format!(
        "SELECT e.work_id, e.id, e.key, e.label, COUNT(m.id), COALESCE(SUM(m.pages), 0),
                {page}, e.custom_cover_sha256
           FROM edition e
           LEFT JOIN member m ON m.edition_id = e.id{joined}
          WHERE 1 = 1{clause} AND e.work_id IN (SELECT value FROM json_each(?))
          GROUP BY e.id
          ORDER BY e.work_id, e.key"
    );
    let mut params: Vec<&dyn rusqlite::ToSql> = account
        .bound()
        .iter()
        .map(|r| r as &dyn rusqlite::ToSql)
        .collect();
    params.extend(account.bound().iter().map(|r| r as &dyn rusqlite::ToSql));
    params.extend(account.bound().iter().map(|r| r as &dyn rusqlite::ToSql));
    params.extend(access.bound().iter().map(|r| r as &dyn rusqlite::ToSql));
    params.push(&wanted);

    let mut stmt =
        prepare(conn, &sql).map_err(|e| format!("preparing the edition listing: {e}"))?;
    let rows = stmt
        .query_map(params.as_slice(), |row| {
            Ok((
                row.get::<_, i64>(0)?,
                row.get::<_, i64>(1)?,
                EditionCard {
                    key: row.get(2)?,
                    label: row.get(3)?,
                    members: row.get(4)?,
                    pages: row.get(5)?,
                    missing: 0,
                    page_zero_sha256: row.get(6)?,
                    page_zero_path: row.get(7)?,
                    book: false,
                    author: None,
                    custom_cover_sha256: row.get(8)?,
                },
            ))
        })
        .map_err(|e| format!("listing editions: {e}"))?
        .collect::<rusqlite::Result<Vec<(i64, i64, EditionCard)>>>()
        .map_err(|e| format!("reading editions: {e}"))?;

    let edition_ids: Vec<i64> = rows.iter().map(|(_, id, _)| *id).collect();
    let missing = missing_by_edition(conn, account, &edition_ids)?;
    let mut meta_by_edition = edition_meta_among(conn, account, &edition_ids)?;

    let mut by_work: HashMap<i64, Vec<EditionCard>> = HashMap::new();
    for (work_id, edition_id, card) in rows {
        let (book, coverless, author) = meta_by_edition
            .remove(&edition_id)
            .map_or((false, false, None), |m| {
                (m.book, m.coverless.unwrap_or(false), m.author)
            });
        let (page_zero_sha256, page_zero_path) = if coverless {
            (None, None)
        } else {
            (card.page_zero_sha256, card.page_zero_path)
        };
        by_work.entry(work_id).or_default().push(EditionCard {
            missing: missing.get(&edition_id).copied().unwrap_or(0),
            page_zero_sha256,
            page_zero_path,
            book,
            author,
            ..card
        });
    }
    Ok(by_work)
}

/// The scan row for the exact path of member `member` under its source root.
fn member_scan_for(member: &str, root: &str, scan: &str) -> String {
    format!(
        "LEFT JOIN root {root} ON {root}.id = {member}.root_id
         LEFT JOIN scan_entry {scan}
           ON {scan}.root_id  = {member}.root_id
          AND {scan}.rel_path = ltrim(substr({member}.path, length({root}.path) + 1), '/')"
    )
}

/// The scan row for the exact path of member `m` under its source root.
pub(crate) const MEMBER_SCAN: &str = "
    LEFT JOIN root r ON r.id = m.root_id
    LEFT JOIN scan_entry se
      ON se.root_id  = m.root_id
     AND se.rel_path = ltrim(substr(m.path, length(r.path) + 1), '/')";

/// SQL predicate matching a `scan_entry` alias for a recounted reflowable EPUB
/// with no built-in raster cover.
///
/// Checking `counted_by IS NOT NULL` prevents pre-recount EPUB rows from being
/// classified as coverless before the post-migration recount fills `cover_entry`.
fn known_coverless_epub(scan: &str) -> String {
    let epub = taiyaku_read::Format::EpubReflow
        .token()
        .unwrap_or("epub-reflow");
    format!(
        "{scan}.format = '{epub}' AND {scan}.counted_by IS NOT NULL AND {scan}.cover_entry IS NULL"
    )
}

struct EditionMeta {
    book: bool,
    coverless: Option<bool>,
    author: Option<String>,
}

/// Batched scan metadata (`book`, first paged visible member's `coverless`,
/// first non-null `author`) per edition in `edition_ids`, restricted to `access`.
fn edition_meta_among(
    conn: &Connection,
    access: &Access,
    edition_ids: &[i64],
) -> Result<HashMap<i64, EditionMeta>, String> {
    if edition_ids.is_empty() {
        return Ok(HashMap::new());
    }
    let coverless = known_coverless_epub("se");
    let members = member_clause(access);
    let sql = format!(
        "SELECT m.edition_id,
                COALESCE(se.format = ?, 0),
                m.pages > 0,
                COALESCE({coverless}, 0),
                se.author
           FROM member m
           {MEMBER_SCAN}
          WHERE m.edition_id IN (SELECT value FROM json_each(?)){members}
          ORDER BY m.edition_id, m.ordinal"
    );
    let token = taiyaku_read::Format::EpubReflow.token();
    let wanted =
        serde_json::to_string(edition_ids).map_err(|e| format!("encoding edition ids: {e}"))?;
    let mut params: Vec<&dyn rusqlite::ToSql> = vec![&token, &wanted];
    params.extend(access.bound().iter().map(|r| r as &dyn rusqlite::ToSql));

    let mut stmt =
        prepare(conn, &sql).map_err(|e| format!("preparing the edition metadata listing: {e}"))?;
    let rows = stmt
        .query_map(params.as_slice(), |row| {
            Ok((
                row.get::<_, i64>(0)?,
                row.get::<_, bool>(1)?,
                row.get::<_, bool>(2)?,
                row.get::<_, bool>(3)?,
                row.get::<_, Option<String>>(4)?,
            ))
        })
        .map_err(|e| format!("listing edition metadata: {e}"))?;
    let mut out: HashMap<i64, EditionMeta> = HashMap::new();
    for row in rows {
        let (edition_id, is_book, has_pages, is_coverless, author) =
            row.map_err(|e| format!("reading edition metadata: {e}"))?;
        let entry = out.entry(edition_id).or_insert(EditionMeta {
            book: false,
            coverless: None,
            author: None,
        });
        if is_book {
            entry.book = true;
        }
        if entry.coverless.is_none() && has_pages {
            entry.coverless = Some(is_coverless);
        }
        if entry.author.is_none() && author.is_some() {
            entry.author = author;
        }
    }
    Ok(out)
}

/// The editions among `edition_ids` whose members were walked as reflowable
/// EPUBs, read back from `scan_entry` as [`missing_by_edition`] reads, since
/// a member row holds no format (O69).
///
/// # Errors
///
/// Returns an error if SQLite fails.
pub fn books_among(conn: &Connection, edition_ids: &[i64]) -> Result<HashSet<i64>, String> {
    Ok(edition_meta_among(conn, &Access::Every, edition_ids)?
        .into_iter()
        .filter_map(|(id, meta)| meta.book.then_some(id))
        .collect())
}

struct WorkEditionRow {
    id: i64,
    key: String,
    custom_cover_sha256: Option<String>,
}

fn work_edition_rows(
    conn: &Connection,
    work_id: i64,
) -> Result<impl Iterator<Item = (WorkEditionRow, Option<EditionMeta>)> + use<>, String> {
    let failed = |e: rusqlite::Error| format!("reading the editions of work {work_id}: {e}");
    let keyed: Vec<WorkEditionRow> = conn
        .prepare_cached(
            "SELECT e.id, e.key,
                    COALESCE(e.custom_cover_sha256, w.custom_cover_sha256)
               FROM edition e
               JOIN work w ON w.id = e.work_id
              WHERE e.work_id = ?1",
        )
        .map_err(failed)?
        .query_map([work_id], |row| {
            Ok(WorkEditionRow {
                id: row.get(0)?,
                key: row.get(1)?,
                custom_cover_sha256: row.get(2)?,
            })
        })
        .map_err(failed)?
        .collect::<rusqlite::Result<_>>()
        .map_err(failed)?;
    let ids: Vec<i64> = keyed.iter().map(|row| row.id).collect();
    let mut meta = edition_meta_among(conn, &Access::Every, &ids)?;
    Ok(keyed.into_iter().map(move |row| {
        let facts = meta.remove(&row.id);
        (row, facts)
    }))
}

/// The keys of work `work_id`'s editions that are books, as [`books_among`]
/// tells them, so a server reading a work's editions tells a book as this
/// listing does, whatever its file is named.
///
/// # Errors
///
/// Returns an error if SQLite fails.
pub fn book_keys(conn: &Connection, work_id: i64) -> Result<HashSet<String>, String> {
    Ok(work_edition_rows(conn, work_id)?
        .filter_map(|(row, meta)| meta.is_some_and(|meta| meta.book).then_some(row.key))
        .collect())
}

/// The keys of work `work_id`'s editions whose first paged member is a
/// recounted reflowable EPUB with no built-in raster cover and no custom cover
/// on the edition or work.
///
/// # Errors
///
/// Returns an error if SQLite fails.
pub fn coverless_book_keys(conn: &Connection, work_id: i64) -> Result<HashSet<String>, String> {
    Ok(work_edition_metadata(conn, work_id)?.coverless)
}

/// Edition metadata for one OPDS work feed. The feed uses only the entries
/// the viewer is allowed to see.
#[derive(Debug, Default)]
pub struct WorkEditionMetadata {
    pub books: HashSet<String>,
    pub coverless: HashSet<String>,
    pub custom_covers: HashMap<String, String>,
}

/// Read book classification and effective artwork for all of a work's editions.
///
/// # Errors
///
/// Returns an error if SQLite fails.
pub fn work_edition_metadata(
    conn: &Connection,
    work_id: i64,
) -> Result<WorkEditionMetadata, String> {
    let mut result = WorkEditionMetadata::default();
    for (row, meta) in work_edition_rows(conn, work_id)? {
        if meta.as_ref().is_some_and(|meta| meta.book) {
            result.books.insert(row.key.clone());
        }
        if let Some(digest) = row.custom_cover_sha256 {
            result.custom_covers.insert(row.key, digest);
        } else if meta.and_then(|meta| meta.coverless).unwrap_or(false) {
            result.coverless.insert(row.key);
        }
    }
    Ok(result)
}

/// How many of each edition's members no longer exist on disk.
///
/// **O62.** The scanner deletes a `scan_entry` for a file it no longer meets
/// (`scan::forget_unseen`) while the `member` row survives, so the difference
/// between the two is the fact — no new column is needed, and C1 §5.5's
/// framing of this as "what the store should record when a file vanishes" is
/// answered *nothing further*.
///
/// **Joined on `(root_id, rel_path)`, `scan_entry`'s own `UNIQUE` index**,
/// with the computed string on the *probing* side rather than the probed
/// side — the same shape `proposals::edition_formats` already reads an
/// edition's formats back out of `scan_entry` with, for a different reason.
/// `ltrim` rather than `length(r.path) + 2`: a root stored with a trailing
/// slash makes the fixed-offset arithmetic off by one, and `ltrim` is exact
/// either way, matching how `derive` builds `member.path` as
/// `root.path.join(rel_path)`.
///
/// A member with no root — an imported work's, by design, or one whose root
/// was since removed (`ON DELETE SET NULL`) — never matches the `JOIN root`
/// at all and so is excluded from the count entirely, neither present nor
/// missing: nothing was ever walked for it, so there is no scan fact to read,
/// the same reasoning `edition_formats` states for reporting no format.
///
/// **Takes the caller's access.** Without it this would be a grant leak, which
/// `member_clause`'s own doc calls out as reachable in the default
/// configuration: two roots added the ordinary way merge their chapter files of
/// a volume into one edition, and a caller granted only one of them would be
/// told a `missing` count covering material under the root they cannot see — a
/// fact about material the grant hides. [`member_clause`] is the same clause
/// [`editions_by_work`]'s member join reads for the same reason.
///
/// **O85: a set, not one edition.** **An edition with nothing missing has no
/// row here at all** — `COUNT(*)` over an empty group produces none — so a
/// caller reads its absence as zero rather than expecting a key per edition.
///
/// # Errors
///
/// Returns an error if SQLite fails.
pub fn missing_by_edition(
    conn: &Connection,
    access: &Access,
    edition_ids: &[i64],
) -> Result<HashMap<i64, usize>, String> {
    if edition_ids.is_empty() {
        return Ok(HashMap::new());
    }
    // The edition IDs bind before the account roots in `{members}`.
    let members = member_clause(access);
    let wanted =
        serde_json::to_string(edition_ids).map_err(|e| format!("encoding edition ids: {e}"))?;
    let sql = format!(
        "SELECT m.edition_id, COUNT(*)
           FROM member m
           JOIN root r ON r.id = m.root_id
           LEFT JOIN scan_entry se
                  ON se.root_id  = m.root_id
                 AND se.rel_path = ltrim(substr(m.path, length(r.path) + 1), '/')
          WHERE m.edition_id IN (SELECT value FROM json_each(?)) AND se.rel_path IS NULL{members}
          GROUP BY m.edition_id"
    );
    let mut params: Vec<&dyn rusqlite::ToSql> = vec![&wanted];
    params.extend(access.bound().iter().map(|r| r as &dyn rusqlite::ToSql));

    let mut stmt =
        prepare(conn, &sql).map_err(|e| format!("preparing the missing-member count: {e}"))?;
    let rows = stmt
        .query_map(params_from_iter(params), |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?))
        })
        .map_err(|e| format!("counting missing members: {e}"))?
        .collect::<rusqlite::Result<Vec<(i64, i64)>>>()
        .map_err(|e| format!("reading missing members: {e}"))?;

    Ok(rows
        .into_iter()
        .map(|(id, n)| (id, usize::try_from(n).unwrap_or(0)))
        .collect())
}

/// One work's alignments, with both sides restricted to the caller's roots
/// and seen whole by it.
///
/// [`pair_clause`] comes **before** `a.work_id = ?` so its parameters bind
/// first, which is this module's one parameter rule — text order. Written the
/// other way round the work id takes hole 1 and every root shifts.
///
/// That clause is shared with [`aligned_clause`] rather than written twice:
/// this list and the `aligned` flag beside it are the same question.
fn alignments_of(
    conn: &Connection,
    access: &Access,
    work_id: i64,
) -> Result<Vec<AlignmentCard>, String> {
    let pair = pair_clause(access, access);
    let sql = format!(
        "SELECT a.from_key, a.to_key, a.verdict, a.slots, a.paired
           FROM alignment a
          WHERE {pair}
            AND a.work_id = ?
          ORDER BY a.from_key, a.to_key"
    );
    let mut params: Vec<i64> = pair_bound(access, access).collect();
    params.push(work_id);

    let mut stmt =
        prepare(conn, &sql).map_err(|e| format!("preparing the alignment listing: {e}"))?;
    let rows = stmt
        .query_map(params_from_iter(params), |row| {
            Ok(AlignmentCard {
                from: row.get(0)?,
                to: row.get(1)?,
                verdict: row.get(2)?,
                slots: row.get(3)?,
                paired: row.get(4)?,
            })
        })
        .map_err(|e| format!("listing alignments of work {work_id}: {e}"))?;
    rows.collect::<rusqlite::Result<Vec<AlignmentCard>>>()
        .map_err(|e| format!("reading alignments of work {work_id}: {e}"))
}

/// One row of [`works_of`]'s listing: id, slug, title, volume, range's end,
/// hub, custom cover digest, whether an alignment is in the grant, any
/// mark-as-unread clear id for the calling reader, the issue it is, and
/// [`WorkCard::issue_track`].
type WorkRow = (
    i64,
    String,
    String,
    Option<f64>,
    Option<f64>,
    String,
    Option<String>,
    bool,
    Option<String>,
    Option<IssueCard>,
    Option<i64>,
);

/// Precomputed newest positions, finished work IDs and part-read works'
/// places from one snapshot, avoiding redundant progress and layout queries in
/// `home` and `search`.
#[derive(Clone, Copy)]
struct KnownPositions<'a> {
    newest: &'a HashMap<i64, Newest>,
    done: &'a HashSet<i64>,
    /// [`crate::finished::places`] of every work the listing can hold that is
    /// in `newest` and not in `done`.
    places: &'a HashMap<i64, Place>,
}

/// SQL filter and ordering fragments for [`works_of`], always literal SQL.
#[derive(Clone, Copy)]
struct WorkQuery<'a> {
    predicate: &'a str,
    extra: &'a [&'a dyn rusqlite::ToSql],
    order: &'a str,
}

/// The works matching `query.predicate`, with only the editions this caller may see.
///
/// Separate queries avoid duplicating work rows per edition. `query.extra`
/// binds after the root placeholders, in text order; `account` is the full
/// grant used for edition counts, page 0, and `finished` when `access` narrows
/// to one library.
///
/// [`work_rows`]' listing made cards by [`cards_of`]. [`home`] calls the two
/// apart, to cut its lists to their caps between them.
fn works_of(
    conn: &Connection,
    access: &Access,
    account: &Access,
    user_id: i64,
    query: WorkQuery<'_>,
    known: Option<KnownPositions<'_>>,
) -> Result<Vec<WorkCard>, String> {
    let rows = work_rows(conn, access, account, user_id, query)?;
    cards_of(conn, access, account, user_id, rows, known)
}

/// [`works_of`]'s listing alone: one row for each work matching
/// `query.predicate` with an edition `access` lists, in `query.order`.
fn work_rows(
    conn: &Connection,
    access: &Access,
    account: &Access,
    user_id: i64,
    query: WorkQuery<'_>,
) -> Result<Vec<WorkRow>, String> {
    let aligned = aligned_clause(access, account);
    let listed = listed_editions(access);
    // Placeholders bind in text order, all anonymous: `aligned`'s
    // [`pair_bound`] in the `SELECT` list, then the edition join's roots,
    // then `progress_clear`'s `user_id`, then `query.extra`. See the module header.
    let sql = format!(
        "SELECT DISTINCT w.id, w.slug, w.title, w.volume, w.volume_end, w.hub,
                         w.custom_cover_sha256, {aligned}, pc.clear_id,
                         w.issue_label, w.issue_title, w.issue_track, w.issue_tag
           FROM work w
           {listed}
           LEFT JOIN progress_clear pc ON pc.user_id = ? AND pc.work_id = w.id
          WHERE {}
          ORDER BY {}",
        query.predicate, query.order
    );
    let paired: Vec<i64> = pair_bound(access, account).collect();
    let mut params: Vec<&dyn rusqlite::ToSql> =
        paired.iter().map(|r| r as &dyn rusqlite::ToSql).collect();
    params.extend(access.bound().iter().map(|r| r as &dyn rusqlite::ToSql));
    params.push(&user_id);
    params.extend_from_slice(query.extra);

    let mut stmt = prepare(conn, &sql).map_err(|e| format!("preparing the work listing: {e}"))?;
    stmt.query_map(params.as_slice(), |row| {
        let volume: Option<f64> = row.get(3)?;
        let number: Option<String> = row.get(9)?;
        let track: Option<i64> = row.get(11)?;
        let issue = match number.filter(|_| volume.is_none()) {
            Some(number) => Some(IssueCard {
                number,
                title: row.get(10)?,
                track,
                tag: row.get(12)?,
            }),
            None => None,
        };
        let runs_on = track.filter(|_| issue.is_none());
        Ok((
            row.get(0)?,
            row.get(1)?,
            row.get(2)?,
            volume,
            row.get(4)?,
            row.get(5)?,
            row.get(6)?,
            row.get(7)?,
            row.get(8)?,
            issue,
            runs_on,
        ))
    })
    .map_err(|e| format!("listing works: {e}"))?
    .collect::<rusqlite::Result<_>>()
    .map_err(|e| format!("reading works: {e}"))
}

/// A card for each of `rows`, in their order, as [`works_of`] makes it from
/// [`work_rows`]' listing under the same `access` and `account`. A card reads
/// nothing of another row's work, so the cards of some of a listing's rows are
/// the cards the whole listing gives those works. No two of `rows` may name one
/// work: the second would get a card with no editions.
fn cards_of(
    conn: &Connection,
    access: &Access,
    account: &Access,
    user_id: i64,
    rows: Vec<WorkRow>,
    known: Option<KnownPositions<'_>>,
) -> Result<Vec<WorkCard>, String> {
    // **O85: the editions for the whole set, not one work at a time.** Two
    // statements for any number of works.
    let ids: Vec<i64> = rows.iter().map(|(id, ..)| *id).collect();
    let mut editions = editions_by_work(conn, access, account, &ids)?;
    let owned_positions;
    let owned_done;
    let owned_places;
    let (positions, done, places) = if let Some(known) = known {
        (known.newest, known.done, known.places)
    } else {
        owned_positions = crate::finished::newest_positions_for(conn, user_id, &ids)?;
        owned_done = crate::finished::finished(conn, account, &owned_positions)?;
        let part_read = crate::finished::part_read(&ids, &owned_done);
        owned_places = crate::finished::places(conn, account, &owned_positions, &part_read)?;
        (&owned_positions, &owned_done, &owned_places)
    };

    Ok(rows
        .into_iter()
        .map(
            |(
                id,
                slug,
                title,
                volume,
                volume_end,
                hub,
                custom_cover_sha256,
                aligned,
                cleared,
                issue,
                issue_track,
            )| {
                let editions = editions.remove(&id).unwrap_or_default();
                let pages = editions.iter().map(|e| e.pages).max().unwrap_or(0);
                let position = positions.get(&id);
                let unread = position.is_none();
                let finished = done.contains(&id);
                let opened = opening_edition(
                    &editions,
                    &hub,
                    position.map(|at| at.edition.as_str()),
                    |e| &e.key,
                );
                let author = opened
                    .and_then(|e| e.author.clone())
                    .or_else(|| editions.iter().find_map(|e| e.author.clone()));
                let opens = opened.map_or(hub, |e| e.key.clone());
                // The place is counted in the newest position's edition: on a
                // card that opens another, its page and percent would name
                // pages the card does not open.
                let place = position
                    .filter(|at| at.edition == opens)
                    .and_then(|_| places.get(&id).copied());
                WorkCard {
                    id,
                    slug,
                    title,
                    volume,
                    volume_end,
                    editions,
                    aligned,
                    pages,
                    opens,
                    unread,
                    finished,
                    author,
                    custom_cover_sha256,
                    cleared,
                    place,
                    issue,
                    issue_track,
                }
            },
        )
        .collect())
}

/// Pick the given position's edition if listed, then the hub, then the first
/// visible key, as the served sidecar substitutes for a hidden hub.
/// `editions` is in key order.
fn opening_edition<'a, T>(
    editions: &'a [T],
    hub: &str,
    newest: Option<&str>,
    key: impl Fn(&T) -> &str,
) -> Option<&'a T> {
    let find = |wanted: &str| editions.iter().find(|e| key(e) == wanted);
    newest
        .and_then(find)
        .or_else(|| find(hub))
        .or_else(|| editions.first())
}

/// The edition each of `work_ids` holds this reader's **newest** position in.
///
/// Shares [`crate::finished::newest_positions_for`] so the opening edition and
/// finished status read one `ORDER BY` (`state::NEWEST_FIRST`).
fn opens_by_work(
    conn: &Connection,
    user_id: i64,
    work_ids: &[i64],
) -> Result<HashMap<i64, String>, String> {
    Ok(
        crate::finished::newest_positions_for(conn, user_id, work_ids)?
            .into_iter()
            .map(|(work_id, at)| (work_id, at.edition))
            .collect(),
    )
}

/// One series and its works, or `None` if this caller cannot see it.
///
/// **Narrowed by `scope` as [`series`] is**, card and works alike, so the
/// page a library's tile opens counts and lists what the tile counted (spec
/// §3.6): a series can hold works under several libraries' directories. Each
/// edition's files and pages are still the account's (`editions_by_work`). A
/// library outside the grant, a group the caller does not have, or either
/// holding nothing of the series, answers `None`, the answer for a series that
/// does not exist.
///
/// # Errors
///
/// Returns an error if the query fails.
pub fn one_series(
    conn: &Connection,
    access: &Access,
    user_id: i64,
    id: i64,
    scope: impl Into<Scope>,
) -> Result<Option<(SeriesCard, Vec<WorkCard>)>, String> {
    let _snapshot =
        crate::one_snapshot(conn).map_err(|e| format!("starting a read of a series: {e}"))?;
    let Some(listed) = narrowed(conn, access, scope.into())? else {
        return Ok(None);
    };
    let series_id = format!("[{id}]");
    let empty_done = HashSet::new();
    let Some(mut card) = series_cards(
        conn,
        &listed,
        access,
        user_id,
        Some(&series_id),
        Some(&empty_done),
    )?
    .into_iter()
    .next() else {
        return Ok(None);
    };
    let predicate = format!("w.series_id = ? AND {PRESENT_WORK}");
    let works = works_of(
        conn,
        &listed,
        access,
        user_id,
        WorkQuery {
            predicate: &predicate,
            extra: &[&id],
            order: SERIES_ORDER,
        },
        None,
    )?;
    // Derive the series card's finished count from the same snapshot's work
    // cards so `card.finished == works.iter().filter(|w| w.finished).count()`
    // holds without scanning progress for other series.
    card.finished = i64::try_from(works.iter().filter(|w| w.finished).count()).unwrap_or(i64::MAX);
    Ok(Some((card, works)))
}

/// Allow space for grant parameters and the two parameters per edition end.
pub(crate) const MARK_BATCH: usize = 400;

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct WorkIdentity {
    content_key: String,
    imported: String,
    series_id: Option<i64>,
}

/// Resolve only the requested IDs. `None` means the scope is unavailable or
/// a required ID has no visible match. Explicit works always require a match;
/// a caller comparing the expanded set may allow series to contribute no works.
pub(crate) fn marked_works(
    conn: &Connection,
    account: &Access,
    scope: Scope,
    works: &[i64],
    series: &[i64],
    require_series_match: bool,
) -> Result<Option<BTreeMap<i64, WorkIdentity>>, String> {
    let Some(listed) = narrowed(conn, account, scope)? else {
        return Ok(None);
    };
    let editions = listed_editions(&listed);
    let mut targets = BTreeMap::new();
    for (column, ids, require_match) in [
        ("w.id", works, true),
        ("w.series_id", series, require_series_match),
    ] {
        for chunk in ids.chunks(MARK_BATCH) {
            let wanted = holes(chunk.len());
            let sql = format!(
                "SELECT DISTINCT {column}, w.id, w.content_key, w.imported, w.series_id
                   FROM work w
                   {editions}
                  WHERE {PRESENT_WORK} AND {column} IN ({wanted})"
            );
            let params = listed.bound().iter().chain(chunk);
            let mut stmt =
                prepare(conn, &sql).map_err(|e| format!("preparing the selected works: {e}"))?;
            let rows = stmt
                .query_map(params_from_iter(params), |row| {
                    Ok((
                        row.get::<_, i64>(0)?,
                        row.get::<_, i64>(1)?,
                        WorkIdentity {
                            content_key: row.get(2)?,
                            imported: row.get(3)?,
                            series_id: row.get(4)?,
                        },
                    ))
                })
                .map_err(|e| format!("listing selected works: {e}"))?;
            let mut found = HashSet::new();
            for row in rows {
                let (selected, work, identity) =
                    row.map_err(|e| format!("reading selected works: {e}"))?;
                found.insert(selected);
                targets.insert(work, identity);
            }
            if require_match && found.len() != chunk.len() {
                return Ok(None);
            }
        }
    }
    Ok(Some(targets))
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct OpeningEdition {
    pub(crate) id: i64,
    pub(crate) key: String,
}

/// Openings for a batch already filtered to the listing's works. Resolve using
/// the account's full grant, which can include editions outside that listing.
pub(crate) fn opening_editions(
    conn: &Connection,
    account: &Access,
    user: i64,
    works: &[i64],
) -> Result<HashMap<i64, OpeningEdition>, String> {
    let listed = listed_editions(account);
    let wanted = holes(works.len());
    let sql = format!(
        "SELECT w.id, w.hub, e.id, e.key
           FROM work w
           {listed}
          WHERE w.id IN ({wanted})
          ORDER BY w.id, e.key"
    );
    let mut stmt =
        prepare(conn, &sql).map_err(|e| format!("preparing the selected editions: {e}"))?;
    let rows = stmt
        .query_map(
            params_from_iter(account.bound().iter().chain(works)),
            |row| {
                Ok((
                    row.get::<_, i64>(0)?,
                    row.get::<_, String>(1)?,
                    OpeningEdition {
                        id: row.get(2)?,
                        key: row.get(3)?,
                    },
                ))
            },
        )
        .map_err(|e| format!("listing selected editions: {e}"))?;
    let mut by_work = HashMap::<i64, (String, Vec<OpeningEdition>)>::new();
    for row in rows {
        let (work, hub, edition) = row.map_err(|e| format!("reading selected editions: {e}"))?;
        by_work
            .entry(work)
            .or_insert_with(|| (hub, Vec::new()))
            .1
            .push(edition);
    }
    let positions = if matches!(account, Access::Every) {
        // Every row, as the unrestricted progress route sends them. A row on
        // an edition the work no longer has comes after the others, and a
        // work with no other opens its hub.
        opens_by_work(conn, user, works)?
    } else {
        let asked = by_work
            .iter()
            .flat_map(|(&work, (_, editions))| editions.iter().map(move |e| (work, e.key.clone())))
            .collect::<Vec<_>>();
        let resumes = crate::finished::mark_resumes(conn, account, user, works, &asked)?;
        for (&work, (_, editions)) in &mut by_work {
            editions.retain(|e| resumes.editions.contains(&(work, e.key.clone())));
        }
        resumes.positions
    };
    Ok(by_work
        .into_iter()
        .filter_map(|(work, (hub, editions))| {
            let edition = opening_edition(
                &editions,
                &hub,
                positions.get(&work).map(String::as_str),
                |e| &e.key,
            )?;
            Some((work, edition.clone()))
        })
        .collect())
}

/// Sort the chapter entry last, since its missing volume would sort it first.
/// Between-volume works share their anchor volume's number and sort before
/// (`between_side = -1`) or after (`+1`) it, keeping real half-volumes between
/// anchors. A range follows the volume it starts at, even if it was written
/// first. Issues follow the volumes, as [`crate::derive::issues::settle`] has them.
///
/// **The one spelling:** [`one_series`], [`cover_edition`] and
/// [`crate::next_volume`] all take a series' order from it.
pub(crate) const SERIES_ORDER: &str = "\
    w.chapter_entry, \
    w.issue_order IS NOT NULL, \
    w.issue_order, \
    COALESCE(w.volume, w.between_volume), \
    COALESCE(w.between_side, 0), \
    w.between_order, \
    w.between_extra, \
    w.between_end, \
    w.volume_end IS NOT NULL, \
    w.volume_end, \
    w.id";

/// One work by slug, or `None` if this caller cannot see it.
///
/// **`None` rather than a refusal for a work the grant hides**, which is the
/// same answer as one that does not exist — deliberately. Distinguishing them
/// tells an unauthorised caller which slugs are real.
///
/// # Errors
///
/// Returns an error if the query fails.
pub fn work(
    conn: &Connection,
    access: &Access,
    user_id: i64,
    slug: &str,
) -> Result<Option<WorkDetail>, String> {
    let Some(card) = works_of(
        conn,
        access,
        access,
        user_id,
        WorkQuery {
            predicate: "w.slug = ?",
            extra: &[&slug],
            order: "w.id",
        },
        None,
    )?
    .into_iter()
    .next() else {
        return Ok(None);
    };
    let alignments = alignments_of(conn, access, card.id)?;
    let series = filed_in(conn, card.id)?;
    Ok(Some(WorkDetail {
        card,
        alignments,
        series,
    }))
}

/// The series `work_id` is filed in, or `None` for an unfiled work.
///
/// Read without the grant: a caller who may see the work sees an edition of
/// it, and so the series that holds it.
fn filed_in(conn: &Connection, work_id: i64) -> Result<Option<SeriesRef>, String> {
    let sql = format!(
        "SELECT s.id, {SERIES_TITLE}
           FROM work w
           JOIN series s ON s.id = w.series_id
           LEFT JOIN series_title st ON st.series_id = s.id
          WHERE w.id = ?1
          GROUP BY s.id"
    );
    query_row(conn, &sql, [work_id], |row| {
        Ok(SeriesRef {
            id: row.get(0)?,
            title: row.get(1)?,
        })
    })
    .optional()
    .map_err(|e| format!("reading the work's series: {e}"))
}

/// The works belonging to no series, which no series-joined query can reach:
/// each book a scan found standing alone, and every hand-imported work, since
/// `import.rs` never writes `series_id` (spec C1 §5.4).
///
/// **A restricted account sees no imported one**, and that needs no branch: an
/// imported member has no `member_root` row, so no grant's `EXISTS` finds one.
/// That is §5.1's rule applying unchanged, not a second one.
///
/// **A library or group narrowing leaves every imported work out of this, by
/// that same rule.** An imported member has no `member_root` row, and the
/// narrowed directory list is never empty ([`library_scope`], [`group_scope`]),
/// so the clause excludes every imported work: an imported work is in no
/// library, and asking for a library or a group asks for what is in it.
///
/// # Errors
///
/// Returns an error if the query fails.
pub fn unfiled(
    conn: &Connection,
    access: &Access,
    user_id: i64,
    scope: impl Into<Scope>,
) -> Result<Vec<WorkCard>, String> {
    let Some(listed) = narrowed(conn, access, scope.into())? else {
        return Ok(Vec::new());
    };
    unfiled_cards(conn, &listed, access, user_id, None, None)
}

/// [`unfiled`] over the directories `access` lists, as [`series_cards`] is
/// [`series`], and in its title order: a digit run by its number, and the
/// query's `NOCASE` title and then id for titles that order calls equal.
fn unfiled_cards(
    conn: &Connection,
    access: &Access,
    account: &Access,
    user_id: i64,
    hits: Option<&str>,
    known: Option<KnownPositions<'_>>,
) -> Result<Vec<WorkCard>, String> {
    let ids = [&hits as &dyn rusqlite::ToSql];
    let (filter, params): (_, &[_]) = if hits.is_some() {
        (" AND w.id IN (SELECT value FROM json_each(?))", &ids)
    } else {
        ("", &[])
    };
    let predicate = format!("w.series_id IS NULL AND w.missing_since IS NULL{filter}");
    let mut cards = works_of(
        conn,
        access,
        account,
        user_id,
        WorkQuery {
            predicate: &predicate,
            extra: params,
            order: "w.title COLLATE NOCASE, w.id",
        },
        known,
    )?;
    cards.sort_by(|a, b| taiyaku_read::digit_run_cmp(&a.title, &b.title));
    Ok(cards)
}

/// The shortest query FTS5's `trigram` tokeniser can answer.
///
/// The three lists the library screen opens on, for one reader.
///
/// `read` is every present work the reader holds a position on and has
/// finished. `continuing` is the rest of them and each series' next item, a
/// volume or its chapter entry ([`crate::next_volume`]), dated as
/// [`with_next_volumes`] says. `added` is the newest works. Each is newest
/// first, filtered by the same grant, narrowed by `library` as [`series`] is,
/// and capped at [`LIST_CAP`], `continuing` after the merge, so that a next
/// item or a grown work newer than the twentieth work being read is listed.
///
/// **Finished is derived from the newest saved position** ([`opens_by_work`]'s
/// order) and its current end observation ([`crate::finished`]), never
/// `completed_at` (O809). A comic needs an anchor reaching its end; an EPUB the
/// visible book's revision; a position without that still resumes in Continue.
///
/// **Ends are checked under `access`, the account's grant, never `library`:**
/// the library filter decides which cards appear.
///
/// **The ordering is `MAX(datetime(updated))` over `progress`:** without the
/// `MAX`, a scalar subquery over a work's positions, one per edition, would
/// return whichever row SQLite reaches first, with no error. `read` keeps this
/// order; `continuing` merges by the same time, [`Newest::read_at`].
///
/// **The listing binds `user_id` twice**, for the predicate and the ordering
/// subquery, after the roots as `works_of` binds `extra`, so a miscount is a
/// hard refusal from `rusqlite` rather than a wrong answer.
///
/// # Errors
///
/// Returns an error if a query fails.
pub fn home(
    conn: &Connection,
    access: &Access,
    user_id: i64,
    scope: impl Into<Scope>,
) -> Result<Home, String> {
    // Classification and card hydration must see the same progress rows.
    let _snapshot =
        crate::one_snapshot(conn).map_err(|e| format!("starting a read of Home: {e}"))?;
    let Some(listed) = narrowed(conn, access, scope.into())? else {
        return Ok(Home {
            continuing: Vec::new(),
            continued: HashMap::new(),
            continuing_times: BTreeMap::new(),
            added: Vec::new(),
            read: Vec::new(),
        });
    };
    let newest = crate::finished::newest_positions_for_home(conn, user_id)?;
    let done = crate::finished::finished(conn, access, &newest)?;
    let nexts = crate::next_volume::next_volumes(conn, access, &newest, &done)?;
    // Once for every part-read work rather than per list, so Home's cost does
    // not turn on which of its lists happen to hold one.
    let part_read = crate::finished::part_read(newest.keys(), &done);
    let places = crate::finished::places(conn, access, &newest, &part_read)?;
    let known = KnownPositions {
        newest: &newest,
        done: &done,
        places: &places,
    };
    // **Rows, and cards only for the rows under a cap.** A reader's positions
    // grow with everything they have ever opened, and a card costs its work's
    // editions, members and scan rows: each list is ordered and cut as rows,
    // and one [`cards_of`] makes the cards of both.
    let positioned = work_rows(
        conn,
        &listed,
        access,
        user_id,
        WorkQuery {
            predicate: "w.id IN (SELECT work_id FROM progress WHERE user_id = ?)
         AND w.missing_since IS NULL",
            extra: &[&user_id, &user_id],
            order: "(SELECT MAX(datetime(updated)) FROM progress p
           WHERE p.work_id = w.id AND p.user_id = ?) DESC",
        },
    )?;
    let cap = usize::try_from(LIST_CAP).unwrap_or(usize::MAX);
    // A card's `finished` is its work's place in `done` ([`cards_of`]).
    let (mut read, continuing): (Vec<WorkRow>, Vec<WorkRow>) = positioned
        .into_iter()
        .partition(|(id, ..)| done.contains(id));
    read.truncate(cap);
    let mut continuing =
        with_next_volumes(conn, &listed, access, user_id, known, continuing, &nexts)?;
    continuing.truncate(cap);
    let (dates, continuing): (Vec<String>, Vec<WorkRow>) = continuing.into_iter().unzip();
    let continued = continued_of(conn, &continuing, dates)?;
    // No work is in both, nor twice in `continuing`: a position is finished or
    // it is not, and a next item holds none, since it starts after the furthest
    // work the reader holds one in, or is an entry they hold none in.
    let kept_read = read.len();
    read.extend(continuing);
    let mut read = cards_of(conn, &listed, access, user_id, read, Some(known))?;
    let continuing = read.split_off(kept_read);
    // **`LIMIT` in the SQL, not `.take()` afterwards.** It keeps the rows read
    // proportional to what the route returns rather than to the size of
    // the library.
    let added = works_of(
        conn,
        &listed,
        access,
        user_id,
        WorkQuery {
            predicate: "w.missing_since IS NULL",
            extra: &[],
            order: "w.id DESC LIMIT 20",
        },
        Some(known),
    )?;

    // A grown work may move up by its arrival, which does not date its reading.
    let continuing_times = continuing
        .iter()
        .filter(|card| !card.unread)
        .filter_map(|card| {
            let time = newest.get(&card.id)?.saved_at.as_deref()?;
            Some((card.id, format!("{}Z", time.replace(' ', "T"))))
        })
        .collect();
    Ok(Home {
        continuing,
        continued,
        continuing_times,
        read,
        added: added.into_iter().take(cap).collect(),
    })
}

/// [`Home::continued`] for `rows`, each dated by the one of `dates` it was
/// sorted by. One statement however many rows (O85).
fn continued_of(
    conn: &Connection,
    rows: &[WorkRow],
    dates: Vec<String>,
) -> Result<HashMap<i64, Continued>, String> {
    let ids: Vec<i64> = rows.iter().map(|(id, ..)| *id).collect();
    let wanted = serde_json::to_string(&ids).map_err(|e| format!("encoding work ids: {e}"))?;
    let mut stmt = prepare(
        conn,
        "SELECT id, series_id FROM work WHERE id IN (SELECT value FROM json_each(?))",
    )
    .map_err(|e| format!("preparing Continue's series: {e}"))?;
    let series: HashMap<i64, Option<i64>> = stmt
        .query_map([wanted], |row| Ok((row.get(0)?, row.get(1)?)))
        .map_err(|e| format!("listing Continue's series: {e}"))?
        .collect::<rusqlite::Result<_>>()
        .map_err(|e| format!("reading Continue's series: {e}"))?;
    Ok(ids
        .into_iter()
        .zip(dates)
        .map(|(id, at)| {
            let series_id = series.get(&id).copied().flatten();
            (id, Continued { series_id, at })
        })
        .collect())
}

/// `continuing` and the rows of `nexts` in one list, newest first: a next
/// item by its `since`, a continuing work by its last read, and a grown one by
/// the later of that and the newest arrival `account` sees on its newest
/// position's edition ([`crate::next_volume::arrived`]).
///
/// **Grown is a newest position saved with an end it no longer proves**: the
/// edition grew past the reader, or the grant hides the end, so only a file
/// arriving after the read brings it back. A position saved with no end dates
/// by its read alone, so a chapter landing mid-read does not move it.
fn with_next_volumes(
    conn: &Connection,
    listed: &Access,
    account: &Access,
    user_id: i64,
    known: KnownPositions<'_>,
    continuing: Vec<WorkRow>,
    nexts: &[Next],
) -> Result<Vec<(String, WorkRow)>, String> {
    let ids: Vec<i64> = nexts.iter().map(|next| next.work_id).collect();
    // The next items' rows are read through `listed`, so a page that does
    // not hold one drops it.
    let rows = if ids.is_empty() {
        Vec::new()
    } else {
        let extra: Vec<&dyn rusqlite::ToSql> =
            ids.iter().map(|id| id as &dyn rusqlite::ToSql).collect();
        let predicate = format!("w.id IN ({}) AND w.missing_since IS NULL", holes(ids.len()));
        work_rows(
            conn,
            listed,
            account,
            user_id,
            WorkQuery {
                predicate: &predicate,
                extra: &extra,
                order: "w.id",
            },
        )?
    };
    let since: HashMap<i64, &str> = nexts
        .iter()
        .map(|next| (next.work_id, next.since.as_str()))
        .collect();
    let grown: Vec<(i64, Option<String>)> = continuing
        .iter()
        .filter_map(|(id, ..)| {
            let at = known.newest.get(id)?;
            at.end().is_some().then(|| (*id, Some(at.edition.clone())))
        })
        .collect();
    let arrivals = crate::next_volume::arrived(conn, account, &grown)?;
    let mut merged: Vec<(&str, WorkRow)> = continuing
        .into_iter()
        .map(|row| {
            let read_at = known
                .newest
                .get(&row.0)
                .map_or("", |at| at.read_at.as_str());
            let arrival = arrivals.get(&row.0).map_or("", String::as_str);
            (read_at.max(arrival), row)
        })
        .chain(
            rows.into_iter()
                .map(|row| (since.get(&row.0).copied().unwrap_or_default(), row)),
        )
        .collect();
    // Stable over `continuing` first, so a tie keeps the work already being
    // read ahead of the one not yet begun.
    merged.sort_by(|a, b| b.0.cmp(a.0));
    Ok(merged
        .into_iter()
        .map(|(at, row)| (at.to_owned(), row))
        .collect())
}

/// The work whose hub cover stands for this series.
///
/// **A fallback, not a lookup.** `series.cover_work_id` exists in migration 1
/// and nothing but a test writes it, so it is NULL for every series a scan has
/// produced; `PATCH /api/library/series/{id}` has no field for it either —
/// `SeriesEdit` covers titles, reading, tags and external ids, not a cover.
///
/// The fallback is the lowest-`volume` work this caller may see, `w.id` as the
/// tiebreak so a series of volume-less works answers the same row every time
/// rather than whichever the b-tree returned. The series' chapter entry is
/// the fallback only where the caller sees no other work of the series.
///
/// A hand-set cover still has to survive the filter: a reader granted one root
/// must not be handed a cover generated from a root they cannot see.
///
/// Both steps are one ordering, [`cover_edition`]'s, which [`series`] reads
/// too, so a grid row's `cover` and this one are the same edition for the
/// same access; a grid narrowed by `library` reads a narrower one.
///
/// # Errors
///
/// Returns an error if the query fails.
pub fn cover_work(
    conn: &Connection,
    access: &Access,
    series_id: i64,
) -> Result<Option<CoverTarget>, String> {
    // **`.optional()`, because a series id that does not exist is not an
    // error.** Without it `query_row` returns `QueryReturnedNoRows`, so
    // `/series/9999/cover` would answer with a failure while `/series/9999`
    // answers 404, an enumeration oracle — exactly the distinction `one_series`
    // goes out of its way not to expose.
    cover_target(conn, access, series_id)
        .optional()
        .map(Option::flatten)
        .map_err(|e| format!("reading the cover of series {series_id}: {e}"))
}

/// Which work and which of its editions a cover comes from.
///
/// **The edition matters.** Redirecting to `work.hub` would serve page 0 of an
/// edition the grant hides when the hub is outside it: grant `Manga` (key `en`)
/// and not `Manga (RAW)` (key `raw`, the hub).
#[derive(Debug, Clone, PartialEq)]
pub struct CoverTarget {
    pub work_id: i64,
    pub slug: String,
    /// The first edition of that work this caller may see, never `work.hub`
    /// unless the two coincide.
    pub edition: String,
    /// The `sha256` of the member holding that edition's page 0, or `None`
    /// when none of its members holds a page. See [`page_zero_member`].
    pub page_zero_sha256: Option<String>,
    /// That member's path, as [`EditionCard::page_zero_path`] holds it.
    pub page_zero_path: Option<String>,
    /// The SHA-256 digest of a custom cover uploaded for the cover work, when set.
    pub work_custom_cover_sha256: Option<String>,
    /// The SHA-256 digest of a custom cover uploaded for the cover edition, when set.
    pub edition_custom_cover_sha256: Option<String>,
}

/// One query for the cover, rather than building every `WorkCard` in the
/// series to read one id off the front.
///
/// One row for a series that exists, holding no cover where [`cover_edition`]
/// finds none, and no row for one that does not.
fn cover_target(
    conn: &Connection,
    access: &Access,
    series_id: i64,
) -> rusqlite::Result<Option<CoverTarget>> {
    let cover = cover_edition(access);
    let page = page_zero_member("ce", access);
    let sql = format!(
        "SELECT cw.id, cw.slug, ce.key, {page}, cw.custom_cover_sha256, ce.custom_cover_sha256
           FROM series s
           LEFT JOIN edition ce ON ce.id = {cover}
           LEFT JOIN work cw ON cw.id = ce.work_id
          WHERE s.id = ?"
    );
    let params = cover_target_bound(access).chain([series_id]);
    query_row(conn, &sql, rusqlite::params_from_iter(params), |row| {
        cover_at(row, 0)
    })
}

/// `{page}`'s roots, once per column, then `{cover}`'s, in text order.
fn cover_target_bound(access: &Access) -> impl Iterator<Item = i64> + '_ {
    access
        .bound()
        .iter()
        .chain(access.bound())
        .copied()
        .chain(cover_edition_bound(access))
}

/// What the series cover route can serve under the caller's grant.
#[derive(Debug)]
pub enum SeriesCover {
    Custom(String),
    Fallback(CoverTarget),
}

/// Resolve the series override or its fallback from one SQLite snapshot.
///
/// # Errors
///
/// Returns an error if the query fails.
pub fn series_cover(
    conn: &Connection,
    access: &Access,
    id: i64,
) -> Result<Option<SeriesCover>, String> {
    let cover = cover_edition(access);
    let page = page_zero_member("ce", access);
    let visible = visible_series(access);
    // Only rank fallback editions when there's no series override to serve.
    let sql = format!(
        "SELECT s.custom_cover_sha256,
                cw.id, cw.slug, ce.key, {page}, cw.custom_cover_sha256, ce.custom_cover_sha256
           FROM series s
           LEFT JOIN edition ce ON ce.id = CASE WHEN s.custom_cover_sha256 IS NULL THEN {cover} END
           LEFT JOIN work cw ON cw.id = ce.work_id
          WHERE s.id = ?
            AND CASE WHEN s.custom_cover_sha256 IS NULL THEN ce.id IS NOT NULL ELSE {visible} END"
    );
    let params = cover_target_bound(access)
        .chain([id])
        .chain(access.bound().iter().copied());
    query_row(conn, &sql, rusqlite::params_from_iter(params), |row| {
        if let Some(digest) = row.get::<_, Option<String>>(0)? {
            return Ok(Some(SeriesCover::Custom(digest)));
        }
        Ok(cover_at(row, 1)?.map(SeriesCover::Fallback))
    })
    .optional()
    .map(Option::flatten)
    .map_err(|e| format!("reading the cover of series {id}: {e}"))
}

/// The [`CoverTarget`] in the seven columns from `at`: the work's id and slug,
/// the edition's key, [`page_zero_member`]'s two, and the work/edition custom
/// cover digests. `None` where the work's id is NULL.
fn cover_at(row: &rusqlite::Row<'_>, at: usize) -> rusqlite::Result<Option<CoverTarget>> {
    let Some(work_id) = row.get::<_, Option<i64>>(at)? else {
        return Ok(None);
    };
    Ok(Some(CoverTarget {
        work_id,
        slug: row.get(at + 1)?,
        edition: row.get(at + 2)?,
        page_zero_sha256: row.get(at + 3)?,
        page_zero_path: row.get(at + 4)?,
        work_custom_cover_sha256: row.get(at + 5)?,
        edition_custom_cover_sha256: row.get(at + 6)?,
    }))
}

#[expect(
    clippy::option_option,
    reason = "distinguishes an absent or hidden target (None) from a visible target with no custom cover (Some(None))"
)]
fn custom_cover_lookup(
    conn: &Connection,
    access: &Access,
    sql: &str,
    trailing: &[&dyn rusqlite::ToSql],
    what: &str,
) -> Result<Option<Option<String>>, String> {
    let mut params: Vec<&dyn rusqlite::ToSql> = access
        .bound()
        .iter()
        .map(|r| r as &dyn rusqlite::ToSql)
        .collect();
    params.extend_from_slice(trailing);
    query_row(conn, sql, params.as_slice(), |row| row.get(0))
        .optional()
        .map_err(|e| format!("reading custom cover for {what}: {e}"))
}

/// The `custom_cover_sha256` digest of series `id` when visible under `access`.
///
/// Returns `Ok(None)` when the series does not exist or `access` sees no
/// present edition in it, and `Ok(Some(digest))` otherwise.
///
/// # Errors
///
/// Returns an error if the query fails.
pub fn series_custom_cover(
    conn: &Connection,
    access: &Access,
    id: i64,
) -> Result<Option<Option<String>>, String> {
    let visible = visible_series(access);
    let sql = format!(
        "SELECT s.custom_cover_sha256
           FROM series s
          WHERE {visible}
            AND s.id = ?"
    );
    custom_cover_lookup(conn, access, &sql, &[&id], &format!("series {id}"))
}

/// Whether series `s` has a present edition visible to the caller.
fn visible_series(access: &Access) -> String {
    series_with_an_edition("s.id", access)
}

/// Whether the series `id` names, a column of the statement around it, is one
/// a listing shows somebody: some work of it is present and has an edition.
pub(crate) fn series_shown(id: &str) -> String {
    series_with_an_edition(id, &Access::Every)
}

/// Whether the series `id` names, a column of the statement around it, shows a comic
/// issue. [`crate::derive::issues::settle`] orders the books of just those series, so
/// this says what [`SERIES_ORDER`] does. `work.issue_label` alone does not: an issue
/// whose file is gone keeps it.
pub(crate) fn series_shows_issue(id: &str) -> String {
    format!(
        "EXISTS (SELECT 1 FROM work w
                 WHERE w.series_id = {id} AND w.issue_order IS NOT NULL)"
    )
}

fn series_with_an_edition(id: &str, access: &Access) -> String {
    let clause = root_clause(access);
    format!(
        "EXISTS (SELECT 1 FROM work w
                 JOIN edition e ON e.work_id = w.id{clause}
                 WHERE w.series_id = {id} AND {PRESENT_WORK})"
    )
}

/// The `custom_cover_sha256` digest of work `slug` when visible under `access`.
///
/// Returns `Ok(None)` when the work does not exist or `access` sees no
/// edition of it, and `Ok(Some(digest))` otherwise.
///
/// # Errors
///
/// Returns an error if the query fails.
pub fn work_custom_cover(
    conn: &Connection,
    access: &Access,
    slug: &str,
) -> Result<Option<Option<String>>, String> {
    let clause = root_clause(access);
    let sql = format!(
        "SELECT w.custom_cover_sha256
           FROM work w
          WHERE EXISTS (SELECT 1 FROM edition e WHERE e.work_id = w.id{clause})
            AND w.slug = ?"
    );
    custom_cover_lookup(conn, access, &sql, &[&slug], &format!("work `{slug}`"))
}

/// The effective custom cover digest (`COALESCE(e.custom_cover_sha256,
/// w.custom_cover_sha256)`) of edition `edition` on work `slug` when visible
/// under `access`.
///
/// Returns `Ok(None)` when the work or edition does not exist or `access` hides
/// that edition, and `Ok(Some(digest))` otherwise.
///
/// # Errors
///
/// Returns an error if the query fails.
pub fn edition_custom_cover(
    conn: &Connection,
    access: &Access,
    slug: &str,
    edition: &str,
) -> Result<Option<Option<String>>, String> {
    let clause = root_clause(access);
    let sql = format!(
        "SELECT COALESCE(e.custom_cover_sha256, w.custom_cover_sha256)
           FROM work w
           JOIN edition e ON e.work_id = w.id{clause}
          WHERE w.slug = ? AND e.key = ?"
    );
    custom_cover_lookup(
        conn,
        access,
        &sql,
        &[&slug, &edition],
        &format!("`{slug}` edition `{edition}`"),
    )
}

/// One member of an edition as [`visible_members`] reads it from the store.
/// The caller pairs these with the sidecar's members by position, and
/// `sha256` and `path` let it check the pairing: its sidecar may predate a
/// scan that moved another member to an ordinal, and a flag paired with the
/// wrong member would send an account a member its grant hides.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SeenMember {
    pub sha256: String,
    pub path: String,
    pub visible: bool,
}

/// For each edition key of the work (or only `edition`), its members in
/// ordinal order, each with whether `access` sees it. Not asked for
/// `Access::Every`.
///
/// **What narrowing a merged edition reads (spec §3.8).** `visible` is
/// [`member_clause`]'s test, so a member is visible here exactly when browse
/// counts it. Ordinal order is the order the sidecar lists an edition's
/// members in. An edition with no member has no entry.
///
/// # Errors
///
/// Returns an error if the query fails.
pub fn visible_members(
    conn: &Connection,
    access: &Access,
    slug: &str,
    edition: Option<&str>,
) -> Result<HashMap<String, Vec<SeenMember>>, String> {
    // `1` and the clause's leading ` AND …` make the flag; the clause's holes
    // come first in the text, so its roots are bound before the slug.
    let seen = member_clause(access);
    let only = if edition.is_some() {
        " AND e.key = ?"
    } else {
        ""
    };
    let sql = format!(
        "SELECT e.key, m.sha256, m.path, 1{seen}
           FROM work w
           JOIN edition e ON e.work_id = w.id
           JOIN member m ON m.edition_id = e.id
          WHERE w.slug = ?{only}
          ORDER BY e.key, m.ordinal"
    );
    let mut params: Vec<&dyn rusqlite::ToSql> = access
        .bound()
        .iter()
        .map(|r| r as &dyn rusqlite::ToSql)
        .collect();
    params.push(&slug);
    if let Some(key) = &edition {
        params.push(key);
    }
    let mut stmt =
        prepare(conn, &sql).map_err(|e| format!("preparing `{slug}`'s member listing: {e}"))?;
    let rows = stmt
        .query_map(params.as_slice(), |row| {
            Ok((
                row.get::<_, String>(0)?,
                SeenMember {
                    sha256: row.get(1)?,
                    path: row.get(2)?,
                    visible: row.get(3)?,
                },
            ))
        })
        .map_err(|e| format!("listing `{slug}`'s visible members: {e}"))?;
    let mut out: HashMap<String, Vec<SeenMember>> = HashMap::new();
    for row in rows {
        let (key, member) = row.map_err(|e| format!("reading `{slug}`'s visible members: {e}"))?;
        out.entry(key).or_default().push(member);
    }
    Ok(out)
}

/// Whether `access` is sent a file of digest `sha256` in work `on.0`'s edition
/// `on.1`: whether [`member_clause`] lets a member of it through. An edition can
/// hold files of several libraries, so seeing the edition does not answer it.
///
/// # Errors
///
/// Returns an error if the query fails.
pub(crate) fn sends_file(
    conn: &Connection,
    access: &Access,
    on: (i64, &str),
    sha256: &str,
) -> Result<bool, String> {
    let sql = format!(
        "SELECT EXISTS (SELECT 1 FROM member m JOIN edition e ON e.id = m.edition_id
                         WHERE e.work_id = ? AND e.key = ? AND m.sha256 = ?{})",
        member_clause(access)
    );
    let mut params: Vec<&dyn rusqlite::ToSql> = vec![&on.0, &on.1, &sha256];
    params.extend(access.bound().iter().map(|r| r as &dyn rusqlite::ToSql));
    prepare(conn, &sql)
        .and_then(|mut stmt| stmt.query_row(params.as_slice(), |row| row.get(0)))
        .map_err(|e| {
            format!(
                "reading whether a file of edition `{}` of work {} is sent: {e}",
                on.1, on.0
            )
        })
}

/// Every edition key this caller may see, for every work, keyed by slug.
///
/// **What `taiyaku-serve`'s `/api/works` list and OPDS `works` feed both need
/// instead of a loop.** `browse::work` already answers "only the editions
/// this caller may see" for one work (`WorkCard::editions`'s own contract),
/// but calling it once per work to build a whole-library list would be an N+1
/// — this answers the whole library in one round trip, and the caller does one
/// `HashSet` lookup per edition after that. [`work`] stays the right tool for a
/// caller that already holds one slug — `get_sidecar` and `patch_alignments`
/// need nothing else.
///
/// This is [`root_clause`] alone — no library narrowing, no alignment, no
/// `member_clause` — because the question is only "does this edition keep a
/// member under one of these roots", which [`visible_members`] answers
/// member by member for one work. A work with zero
/// visible editions has no key in the returned map at all, rather than an
/// entry mapping to an empty set — a caller that iterates the map's keys
/// never sees such a work named.
///
/// Answers every edition of every work not marked missing for
/// [`Access::Every`] — though a caller checking for `Every` first, the way
/// `routes::list_works` does, never reaches this call at all.
///
/// # Errors
///
/// Returns an error if the query fails.
pub fn visible_editions(
    conn: &Connection,
    access: &Access,
) -> Result<HashMap<String, HashSet<String>>, String> {
    let clause = root_clause(access);
    let sql = format!(
        "SELECT DISTINCT w.slug, e.key
           FROM work w
           JOIN edition e ON e.work_id = w.id{clause}
          WHERE w.missing_since IS NULL"
    );
    let params: Vec<&dyn rusqlite::ToSql> = access
        .bound()
        .iter()
        .map(|r| r as &dyn rusqlite::ToSql)
        .collect();
    let mut stmt =
        prepare(conn, &sql).map_err(|e| format!("preparing the visible edition listing: {e}"))?;
    let rows = stmt
        .query_map(params.as_slice(), |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })
        .map_err(|e| format!("listing visible editions: {e}"))?;

    let mut out: HashMap<String, HashSet<String>> = HashMap::new();
    for pair in rows {
        let (slug, key) = pair.map_err(|e| format!("reading visible editions: {e}"))?;
        out.entry(slug).or_default().insert(key);
    }
    Ok(out)
}

/// The slugs of the works with a member under a directory `library` reaches
/// ([`crate::reach::of_libraries`]), so a work whose editions are spread is
/// named for each library. A listing narrowed to a library keeps only the
/// editions there ([`library_scope`]); this is for the one view that lists
/// each such work whole.
///
/// **It reads no grant**, so its caller intersects the answer with what
/// [`visible_editions`] allows, as `opds::library_works_by_work` does.
///
/// # Errors
///
/// Returns an error if a query fails.
pub fn held_in(conn: &Connection, library: i64) -> Result<HashSet<String>, String> {
    let dirs = crate::reach::of_libraries(&crate::scan::roots(conn)?, &[library]);
    if dirs.is_empty() {
        return Ok(HashSet::new());
    }
    let mut stmt = prepare(
        conn,
        &format!(
            "SELECT DISTINCT w.slug FROM work w
               JOIN edition e ON e.work_id = w.id
               JOIN member m ON m.edition_id = e.id
              WHERE {}",
            member_under("m", &holes(dirs.len()))
        ),
    )
    .map_err(|e| format!("preparing the works held in library {library}: {e}"))?;
    stmt.query_map(rusqlite::params_from_iter(&dirs), |row| {
        row.get::<_, String>(0)
    })
    .map_err(|e| format!("listing the works held in library {library}: {e}"))?
    .collect::<rusqlite::Result<HashSet<String>>>()
    .map_err(|e| format!("reading the works held in library {library}: {e}"))
}

/// One library as the sidebar lists it.
///
/// `scanned` is whether any of its directories has been walked and holds a last
/// scan, so a library page with nothing in it can say "not read yet" rather
/// than "nothing here". A first scan cancelled after its walk committed leaves
/// the walk's rows and no last scan.
#[derive(Debug, Clone, PartialEq)]
pub struct LibraryEntry {
    pub id: i64,
    pub name: String,
    pub scanned: bool,
}

/// What a first-run screen needs to know, and the only thing that can tell it.
///
/// **Spec C1 §5.5.** `/api/library/series` answers `{ series: [], unfiled: [] }`
/// for "no roots configured" and for "roots configured, scan not yet run"
/// alike, and §8 wants those to be different screens: the difference between
/// "you have no library" and "your library has not been read yet". The answer
/// is per library: each entry says whether that library has been read.
///
/// Read-only, with no writer and no screen of its own.
#[derive(Debug, Clone, PartialEq)]
pub struct Status {
    pub libraries: Vec<LibraryEntry>,
    /// Whether the caller sees only the libraries it was granted. With no
    /// library listed, this tells "none is shared with this account" from
    /// "this server has no library", which are different screens.
    pub restricted: bool,
}

/// The libraries this caller may see, each with whether it has been scanned,
/// by name (`COLLATE NOCASE`), then id: as OPDS lists them, and as unplaced
/// libraries end an arrangement. The sidebar's order is [`crate::arrangement`]'s.
///
/// A library is listed when it has a directory and the caller was granted it
/// ([`Access::grants`]), which for [`Access::Every`] is every library with a
/// directory. **Not every library whose directories the caller reaches**: an
/// account granted Manga reaches the directory Kids holds inside Manga's, and
/// is not listed Kids for that.
///
/// # Errors
///
/// Returns an error if the query fails.
pub fn status(conn: &Connection, access: &Access) -> Result<Status, String> {
    let mut stmt = prepare(
        conn,
        "SELECT l.id, l.name,
                EXISTS (SELECT 1 FROM dir_state d JOIN library_root dr ON dr.root_id = d.root_id
                                   JOIN root t ON t.id = d.root_id
                         WHERE dr.library_id = l.id AND t.last_scan_at IS NOT NULL)
           FROM library l
          WHERE EXISTS (SELECT 1 FROM library_root r WHERE r.library_id = l.id)
          ORDER BY l.name COLLATE NOCASE, l.id",
    )
    .map_err(|e| format!("preparing the library listing: {e}"))?;
    let libraries = stmt
        .query_map([], |row| {
            Ok(LibraryEntry {
                id: row.get(0)?,
                name: row.get(1)?,
                scanned: row.get(2)?,
            })
        })
        .map_err(|e| format!("listing libraries: {e}"))?
        .collect::<rusqlite::Result<Vec<LibraryEntry>>>()
        .map_err(|e| format!("reading libraries: {e}"))?
        .into_iter()
        .filter(|entry| access.grants(entry.id))
        .collect();
    Ok(Status {
        libraries,
        restricted: matches!(access, Access::Only { .. }),
    })
}

#[cfg(test)]
pub(crate) mod tests;
