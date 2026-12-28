//! Accepts that make every later derive undo the last (O1040): a preview
//! withholds each, and no accept that comes to rest by the second derive.

use super::places::{arrived, opens, paired, readers};
use super::*;
use crate::preview::{Grouping, grouping_with_spares};
use crate::proposals::Offer;
use crate::suggestions::{self, Preview};

/// One series, whose volume 2 has an edition of volume 7's key.
const ONE_SERIES: [&str; 4] = [
    "Foo/Foo v02.cbz",
    "Foo/Foo v02 - Korean.cbz",
    "Foo/Foo v06 - Raw.cbz",
    "Foo/Foo v07 - Korean.cbz",
];
/// Two series, matched at the bar by files of one number alone.
const TWO_SERIES: [&str; 4] = [
    "Foobaz/Foobaz v03.cbz",
    "Foobar/Foobar v03 - French.cbz",
    "Foobar/Foobar v03 - Raw.cbz",
    "Foobar/Foobar v02 - Raw.cbz",
];

fn withheld() -> Preview {
    Preview {
        moves: Vec::new(),
        reason: Some("it would make library updates keep moving these files".to_owned()),
        stranded: Vec::new(),
        moves_again: true,
    }
}

/// Every order four files can arrive in.
fn orders() -> Vec<[usize; 4]> {
    let mut orders = Vec::new();
    for a in 0..4 {
        for b in (0..4).filter(|b| *b != a) {
            for c in (0..4).filter(|c| *c != a && *c != b) {
                orders.push([a, b, c, 6 - a - b - c]);
            }
        }
    }
    orders
}

fn accept(conn: &Connection, id: i64) {
    assert_eq!(suggestions::accept(conn, id, None), Ok(Offer::Made(())));
}

/// Whether derives go on moving files, once the first has settled what it can.
fn turns(conn: &Connection) -> bool {
    let places = || {
        derived(conn);
        grouping_with_spares(conn).expect("reads where the files are")
    };
    places();
    places();
    places() != places()
}

/// Pairs files of a library that has arrived, and answers the pair to accept.
type Plan<'p> = dyn Fn(&Connection, &scan::Root) -> i64 + 'p;

/// Previews and then accepts the pair each of `plans` prepares, over `files` in
/// every order of arrival: withheld where the accept makes derives take turns, and
/// only there. Answers in how many orders each plan's did.
fn turning<const N: usize>(files: [&str; 4], plans: [&Plan<'_>; N]) -> [usize; N] {
    let mut turned = [0; N];
    for order in orders() {
        let tree = crate::tests::tempdir("turns");
        let library = store();
        let conn = library.conn();
        let root = arrived(&conn, tree.path(), &order.map(|at| files[at]));
        for (plan, turned) in plans.iter().zip(&mut turned) {
            let conn = crate::private_copy(&conn).expect("copies the store");
            let id = plan(&conn, &root);
            let written = conn.total_changes();

            let preview = suggestions::preview(&conn, id).expect("previews");

            assert_eq!(conn.total_changes(), written, "a preview writes nothing");
            accept(&conn, id);
            if turns(&conn) {
                *turned += 1;
                assert_eq!(preview, withheld(), "{order:?}");
            } else {
                // In some orders the join step refuses the pair, for a taken key.
                assert!(!preview.moves_again, "{order:?}");
                assert_eq!(
                    preview.moves.is_empty(),
                    preview.reason.is_some(),
                    "{order:?}"
                );
            }
        }
    }
    turned
}

/// The pair of volumes 2 and 6 at `six` and of 2 and 7 at `seven`.
fn sixth_and_seventh(conn: &Connection, root: &scan::Root, six: f64, seven: f64) -> [i64; 2] {
    let [two, _, raw, korean] = ONE_SERIES;
    [
        paired(conn, root, two, raw, six),
        paired(conn, root, two, korean, seven),
    ]
}

#[test]
fn an_accept_that_takes_turns_with_a_pair_at_the_bar_is_withheld() {
    let turned = turning(
        ONE_SERIES,
        [
            &|conn, root| {
                let [_, seventh] = sixth_and_seventh(conn, root, 0.95, 0.70);
                derived(conn);
                seventh
            },
            &|conn, root| {
                let [sixth, _] = sixth_and_seventh(conn, root, 0.70, 0.95);
                derived(conn);
                sixth
            },
        ],
    );
    assert_eq!(turned, [6, 0]);
}

#[test]
fn an_accept_that_takes_turns_with_an_applied_accept_is_withheld() {
    let after = |conn: &Connection, root: &scan::Root, first: usize| {
        let pairs = sixth_and_seventh(conn, root, 0.70, 0.75);
        accept(conn, pairs[first]);
        derived(conn);
        pairs[1 - first]
    };
    let turned = turning(
        ONE_SERIES,
        [&|conn, root| after(conn, root, 0), &|conn, root| {
            after(conn, root, 1)
        }],
    );
    assert!(turned.iter().all(|orders| *orders > 0), "{turned:?}");
}

#[test]
fn an_accept_that_takes_turns_with_one_no_derive_has_applied_is_withheld() {
    let after = |conn: &Connection, root: &scan::Root, first: usize| {
        let pairs = sixth_and_seventh(conn, root, 0.70, 0.75);
        accept(conn, pairs[first]);
        pairs[1 - first]
    };
    let turned = turning(
        ONE_SERIES,
        [&|conn, root| after(conn, root, 0), &|conn, root| {
            after(conn, root, 1)
        }],
    );
    assert_eq!(turned, [6, 6]);
}

/// The pair of Foobar's volumes 3 and 2, once Foobaz's volume 3 is joined at the
/// bar to each of `matched`.
fn beside_equal_numbers(conn: &Connection, root: &scan::Root, matched: &[(&str, f64)]) -> i64 {
    let [baz, french, _, second] = TWO_SERIES;
    for (file, v) in matched {
        paired(conn, root, baz, file, *v);
    }
    derived(conn);
    paired(conn, root, french, second, 0.70)
}

#[test]
fn an_accept_that_takes_turns_with_a_match_of_equal_numbers_is_withheld() {
    let [_, french, raw, _] = TWO_SERIES;
    let turned = turning(
        TWO_SERIES,
        [
            &|conn, root| beside_equal_numbers(conn, root, &[(french, 0.91)]),
            &|conn, root| beside_equal_numbers(conn, root, &[(raw, 0.91)]),
        ],
    );
    assert_eq!(turned, [6, 0]);
}

#[test]
fn an_accept_that_takes_turns_with_two_matches_of_equal_numbers_is_withheld() {
    let [_, french, raw, _] = TWO_SERIES;
    let turned = turning(
        TWO_SERIES,
        [&|conn, root| beside_equal_numbers(conn, root, &[(french, 0.91), (raw, 0.89)])],
    );
    assert_eq!(turned, [6]);
}

/// Two matches at the bar make files take turns with no accept. The rows of other
/// files are previewed as ever, by their own moves alone, and withheld only where
/// their own accept would do the same.
#[test]
fn a_library_that_takes_turns_by_itself_withholds_no_other_row() {
    let tree = crate::tests::tempdir("turns-by-itself");
    let library = Library::open_in_memory().expect("open");
    let conn = library.conn();
    let other = TWO_SERIES.map(|file| file.replace("Foo", "Moo"));
    let files: Vec<&str> = TWO_SERIES
        .into_iter()
        .chain(other.iter().map(String::as_str))
        .chain(["Quux/Quux v05.cbz", "Corge/Corge v05 - Korean.cbz"])
        .collect();
    let root = arrived(&conn, tree.path(), &files);
    paired(&conn, &root, files[0], files[1], 0.91);
    paired(&conn, &root, files[1], files[3], 0.95);
    paired(&conn, &root, files[4], files[5], 0.91);
    derived(&conn);
    assert!(turns(&conn), "the fixture: {:?}", books(&conn));
    let rests = paired(&conn, &root, files[8], files[9], 0.70);
    let takes_turns = paired(&conn, &root, files[5], files[7], 0.70);

    for _ in 0..2 {
        let preview = suggestions::preview(&conn, rests).expect("previews");
        let moved: Vec<String> = preview.moves.iter().map(|m| file_name(&m.path)).collect();
        assert_eq!(moved.len(), 1, "{moved:?}");
        assert!(files[8..].iter().any(|file| file.ends_with(&moved[0])));
        assert_eq!((preview.moves_again, preview.reason), (false, None));
        assert_eq!(
            suggestions::preview(&conn, takes_turns),
            Ok(withheld()),
            "an accept's own turns"
        );
        // The other of the two states the library goes between.
        derived(&conn);
    }
}

/// Where a derive leaves the files.
fn places(conn: &Connection) -> Grouping {
    derived(conn);
    grouping_with_spares(conn).expect("reads where the files are")
}

/// The names of the files `preview` moves.
fn moved(preview: &Preview) -> Vec<String> {
    preview.moves.iter().map(|m| file_name(&m.path)).collect()
}

/// Accepts `id` in a store a derive has just written, whose `preview` it is:
/// the second derive moves files again and later ones do not, and the preview
/// names each file the accept moved, where it then stays.
fn rests_at_the_second_derive_as(conn: &Connection, id: i64, preview: &Preview) {
    let mut before = grouping_with_spares(conn).expect("reads where the files are");
    accept(conn, id);
    let first = places(conn);
    let rest = places(conn);
    assert_ne!(first, rest, "the fixture: one derive is not enough");
    assert_eq!((places(conn), places(conn)), (rest.clone(), rest.clone()));
    before.retain(|path, at| rest[path] != *at);
    let named: Grouping = preview
        .moves
        .iter()
        .map(|m| (m.path.clone(), m.after.clone()))
        .collect();
    let ends: Grouping = before
        .into_keys()
        .map(|path| (path.clone(), rest[&path].clone()))
        .collect();
    assert_eq!(named, ends);
    assert_eq!((preview.moves_again, &preview.reason), (false, &None));
}

/// The pair's join frees the key that another accepted pair waits for, so that
/// one takes effect a derive later, and both stand.
#[test]
fn an_accept_that_rests_at_the_second_derive_is_offered_where_it_rests() {
    let files = [
        "Foo/Foo v03 - French.cbz",
        "Foo/Foo v06 - Korean.cbz",
        "Foo/Foo v06.cbz",
        "Foo/Foo v02.cbz",
        "Foo/Foo v02 - French.cbz",
    ];
    let tree = crate::tests::tempdir("turns-late");
    let library = store();
    let conn = library.conn();
    let root = arrived(&conn, tree.path(), &files);
    let waits = paired(&conn, &root, files[1], files[3], 0.84);
    let id = paired(&conn, &root, files[2], files[0], 0.70);
    accept(&conn, waits);
    derived(&conn);

    let preview = suggestions::preview(&conn, id).expect("previews");

    rests_at_the_second_derive_as(&conn, id, &preview);
}

/// Gives `check` a library of `files` that the pairs `bar`, at the bar, make
/// take turns, with a reader in every file, and what pairs two more of them.
fn in_turns(
    files: &[&str],
    bar: &[(usize, usize, f64)],
    check: impl Fn(&Connection, &dyn Fn(usize, usize) -> i64),
) {
    let tree = crate::tests::tempdir("turns-already");
    let library = store();
    let conn = library.conn();
    let root = arrived(&conn, tree.path(), files);
    for (one, two, v) in bar {
        paired(&conn, &root, files[*one], files[*two], *v);
    }
    derived(&conn);
    derived(&conn);
    derived(&conn);
    readers(&conn, files);
    let copy = crate::private_copy(&conn).expect("copies the store");
    assert!(turns(&copy), "the fixture: {:?}", books(&copy));
    check(&conn, &|one, two| {
        paired(&conn, &root, files[one], files[two], 0.70)
    });
}

/// A library whose turns leave Foobar's volume 3 with no edition at every other
/// derive.
const EMPTIED_IN_TURNS: [&str; 6] = [
    "Foobar/Foobar v02 - Korean.cbz",
    "Foobaz/Foobaz v02.cbz",
    "Foobaz/Foobaz v02 - Raw.cbz",
    "Foobaz/Foobaz v03 - Raw.cbz",
    "Foobaz/Foobaz v01 - Korean.cbz",
    "Foobaz/Foobaz v03 - French.cbz",
];
const EMPTIES: [(usize, usize, f64); 2] = [(1, 0, 0.97), (5, 2, 0.97)];

/// Whether a place or a note opens nothing.
fn opens_nothing(conn: &Connection) -> bool {
    opens(conn).iter().any(|row| row.contains("nothing"))
}

#[test]
fn a_volume_the_librarys_own_turns_empty_is_named_by_no_row() {
    in_turns(&EMPTIED_IN_TURNS, &EMPTIES, |conn, pair| {
        let id = pair(3, 5);
        let mut emptied = Vec::new();
        for _ in 0..2 {
            let explained = suggestions::explain(conn, id).expect("previews");
            assert_eq!(moved(&explained.preview), <[&str; 0]>::default());
            assert!(explained.preview.reason.is_some());
            assert_eq!(explained.preview.stranded, []);
            derived(conn);
            emptied.push(opens_nothing(conn));
        }
        emptied.sort_unstable();
        assert_eq!(emptied, [false, true], "the fixture: by its own turns");
    });
}

#[test]
fn a_withheld_accept_names_no_volume() {
    in_turns(&EMPTIED_IN_TURNS, &EMPTIES, |conn, pair| {
        let id = pair(1, 3);
        assert_eq!(suggestions::preview(conn, id), Ok(withheld()));
        derived(conn);
        accept(conn, id);
        derived(conn);
        derived(conn);
        assert!(opens_nothing(conn), "the fixture: the accept empties one");
    });
}

/// An accept that ends the turns at the second derive names the volume that is
/// empty where it rests.
#[test]
fn an_accept_that_ends_the_turns_names_the_volume_it_leaves_empty() {
    let files = [
        "Foobaz/Foobaz v02 - French.cbz",
        "Foobar/Foobar v03.cbz",
        "Foobar/Foobar v02.cbz",
        "Foobaz/Foobaz v01 - Korean.cbz",
        "Foobar/Foobar v03 - Korean.cbz",
        "Foobaz/Foobaz v02 - Raw.cbz",
    ];
    let bar = [(4, 5, 0.98), (2, 4, 0.98), (3, 2, 0.90)];
    in_turns(&files, &bar, |conn, pair| {
        let id = pair(0, 3);
        let preview = suggestions::preview(conn, id).expect("previews");
        // The preview starts from the next derive, the other of the two states.
        derived(conn);
        rests_at_the_second_derive_as(conn, id, &preview);
        assert_eq!(preview.stranded.len(), 1, "{:?}", preview.stranded);
        assert!(opens_nothing(conn));
    });
}

/// With the accept derives go round three states, of which the last two differ
/// only by files that the library moves without it.
#[test]
fn an_accept_that_makes_derives_go_round_three_states_is_withheld() {
    let files = [
        "Foobar/Foobar v02 - Raw.cbz",
        "Foobaz/Foobaz v03 - French.cbz",
        "Foobar/Foobar v03 - French.cbz",
        "Foobaz/Foobaz v02 - French.cbz",
        "Foobaz/Foobaz v01 - French.cbz",
        "Foobaz/Foobaz v03 - Korean.cbz",
    ];
    let bar = [(3, 5, 0.98), (5, 0, 0.93)];
    in_turns(&files, &bar, |conn, pair| {
        let id = pair(4, 5);
        for _ in 0..2 {
            assert_eq!(suggestions::preview(conn, id), Ok(withheld()));
            derived(conn);
        }
    });
}

/// Beside files that go on moving by themselves, a row names those its accept
/// moves for good.
#[test]
fn a_file_the_library_moves_by_itself_is_named_by_no_row() {
    let files = [
        "Foobar/Foobar v01.cbz",
        "Foobaz/Foobaz v03 - French.cbz",
        "Foobaz/Foobaz v03 - Raw.cbz",
        "Foobar/Foobar v02 - Korean.cbz",
        "Foobaz/Foobaz v01 - French.cbz",
    ];
    in_turns(&files, &[(4, 2, 0.93), (4, 3, 0.92)], |conn, pair| {
        let id = pair(0, 3);
        let preview = suggestions::preview(conn, id).expect("previews");
        let own = ["Foobar v02 - Korean.cbz", "Foobaz v01 - French.cbz"];
        assert_eq!(moved(&preview), own);
        derived(conn);
        accept(conn, id);
        places(conn);
        let [one, two] = [places(conn), places(conn)];
        assert_ne!(one, two, "the fixture: the turns go on");
        for m in &preview.moves {
            assert_eq!([&one[&m.path], &two[&m.path]], [&m.after; 2]);
        }
    });
}

/// The pair is not refused, and what the library goes on moving is not its doing.
#[test]
fn an_accept_that_changes_nothing_in_a_library_that_takes_turns_says_why() {
    let files = [
        "Foobaz/Foobaz v02.cbz",
        "Foobar/Foobar v03 - Korean.cbz",
        "Foobar/Foobar v01 - Raw.cbz",
        "Foobar/Foobar v03 - French.cbz",
        "Foobar/Foobar v01 - French.cbz",
        "Foobaz/Foobaz v03.cbz",
    ];
    let bar = [(3, 2, 0.96), (2, 4, 0.93), (2, 5, 0.88), (0, 4, 0.94)];
    in_turns(&files, &bar, |conn, pair| {
        let explained = suggestions::explain(conn, pair(1, 4)).expect("previews");
        let preview = Preview {
            moves: Vec::new(),
            reason: Some("the library's matches already decide where these files go".to_owned()),
            stranded: Vec::new(),
            moves_again: false,
        };
        assert_eq!((explained.preview, explained.blocked), (preview, None));
    });
}
