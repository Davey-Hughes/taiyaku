use super::*;
use crate::{Library, credential};

fn library() -> Library {
    Library::open_in_memory().expect("in-memory library")
}

/// A library whose seeded account has been claimed.
///
/// **`by_api_key` refuses a locked account**, so a test about keys needs one
/// somebody could log in as — otherwise it is testing the locked-account
/// refusal by accident. `a_key_on_a_locked_account_authenticates_as_nobody` is
/// the test that wants the other state, and it says so.
fn claimed_library() -> Library {
    let library = library();
    {
        let conn = library.conn();
        let phc = credential::hash_password("claimed").expect("hashes");
        conn.execute("UPDATE user SET password_hash = ?1 WHERE id = 1", [&phc])
            .expect("claims the seeded account");
    }
    library
}

/// A work with one edition and one member — enough to hang a note and a reading
/// position off, which is what `promotion_reaches_the_seeded_row` needs in order
/// to prove they survived.
fn a_work(conn: &rusqlite::Connection) -> i64 {
    let json = r#"{"taiyaku":1,"work":{"title":"T","reading":"rtl"},
        "editions":{"raw":{"label":"R","members":[
          {"path":"raw/v01.cbz","sha256":"deadbeef","pages":300}]}},
        "hub":"raw","alignments":[]}"#;
    let doc = taiyaku_core::Sidecar::from_json(json).expect("parses");
    crate::import::sidecar(conn, &doc, std::path::Path::new("/x/taiyaku.json")).expect("import")
}

#[test]
fn an_account_is_found_by_name_with_its_stored_hash() {
    let library = library();
    let conn = library.conn();
    let phc = credential::hash_password("hunter2").expect("hashes");
    conn.execute("UPDATE user SET password_hash = ?1 WHERE id = 1", [&phc])
        .expect("sets the hash");

    let (account, stored) = by_name(&conn, "local").expect("reads").expect("exists");
    assert_eq!(account.id, 1);
    assert_eq!(account.name, "local");
    assert_eq!(account.role, "admin");
    assert!(
        account.can_download,
        "migration 4 defaults both capabilities on"
    );
    assert!(account.can_stream);
    assert!(credential::verify_password_in(
        &mut credential::WorkingMemory::new(),
        "hunter2",
        &stored
    ));

    assert!(by_name(&conn, "nobody").expect("reads").is_none());
}

#[test]
fn an_api_key_resolves_to_its_owner_and_a_revoked_one_does_not() {
    let library = claimed_library();
    let conn = library.conn();
    let secret = credential::mint_api_key();
    conn.execute(
        "INSERT INTO api_key (user_id, name, secret_sha256) VALUES (1, 'phone', ?1)",
        [credential::token_sha256(&secret)],
    )
    .expect("inserts");

    let found = by_api_key(&conn, &secret)
        .expect("reads")
        .expect("resolves");
    assert_eq!(found.id, 1);
    assert!(by_api_key(&conn, "tyk_wrong").expect("reads").is_none());

    conn.execute("DELETE FROM api_key", []).expect("revokes");
    assert!(by_api_key(&conn, &secret).expect("reads").is_none());
}

/// An expired key is refused, and refused the **same way** a wrong one is — a
/// client cannot tell "this key was real once" from "this key never was".
#[test]
fn an_expired_api_key_is_refused() {
    let library = claimed_library();
    let conn = library.conn();
    let secret = credential::mint_api_key();
    conn.execute(
        "INSERT INTO api_key (user_id, name, secret_sha256, expires)
         VALUES (1, 'old', ?1, datetime('now', '-1 day'))",
        [credential::token_sha256(&secret)],
    )
    .expect("inserts");

    assert!(by_api_key(&conn, &secret).expect("reads").is_none());
}

/// The lookup records that the key was used, because an account screen that
/// lists keys is unusable for deciding which to revoke if every row says the
/// same nothing.
#[test]
fn using_a_key_records_that_it_was_used() {
    let library = claimed_library();
    let conn = library.conn();
    let secret = credential::mint_api_key();
    conn.execute(
        "INSERT INTO api_key (user_id, name, secret_sha256) VALUES (1, 'phone', ?1)",
        [credential::token_sha256(&secret)],
    )
    .expect("inserts");

    let before: Option<String> = conn
        .query_row("SELECT last_used FROM api_key", [], |row| row.get(0))
        .expect("reads");
    assert!(before.is_none(), "a key nobody has used has no last_used");

    by_api_key(&conn, &secret)
        .expect("reads")
        .expect("resolves");

    let after: Option<String> = conn
        .query_row("SELECT last_used FROM api_key", [], |row| row.get(0))
        .expect("reads");
    assert!(
        after.is_some(),
        "using a key did not record that it was used"
    );
}

/// A key presented again is recorded again only once its record is
/// [`KEY_TOUCH_AFTER_SECS`] old: a reader's client sends its key with every
/// page, and each record is a write on the connection every request shares.
#[test]
fn a_key_used_again_is_recorded_again_only_once_its_record_is_old() {
    let library = claimed_library();
    let conn = library.conn();
    let secret = credential::mint_api_key();
    conn.execute(
        "INSERT INTO api_key (user_id, name, secret_sha256) VALUES (1, 'phone', ?1)",
        [credential::token_sha256(&secret)],
    )
    .expect("inserts");
    // The record as it reads once it is `age` seconds old and the key is
    // presented.
    let presented_at = |age: i64| -> (String, String) {
        conn.execute(
            "UPDATE api_key SET last_used = datetime('now', ?1)",
            [format!("-{age} seconds")],
        )
        .expect("ages the record");
        let recorded = || -> String {
            conn.query_row("SELECT last_used FROM api_key", [], |row| row.get(0))
                .expect("reads")
        };
        let before = recorded();
        by_api_key(&conn, &secret)
            .expect("reads")
            .expect("resolves");
        (before, recorded())
    };

    let (before, after) = presented_at(KEY_TOUCH_AFTER_SECS - 60);
    assert_eq!(
        after, before,
        "a record a minute short of the interval was written again"
    );
    let (before, after) = presented_at(KEY_TOUCH_AFTER_SECS + 60);
    assert!(
        after > before,
        "a record a minute past the interval was left at {before}: {after}"
    );
}

/// A record ahead of the clock, as a clock since set back leaves one, is made
/// again at the next use.
#[test]
fn a_key_recorded_ahead_of_the_clock_is_recorded_again() {
    let library = claimed_library();
    let conn = library.conn();
    let secret = create_key(&conn, 1, "phone").expect("creates a key");
    conn.execute(
        "UPDATE api_key SET last_used = datetime('now', '+30 days')",
        [],
    )
    .expect("puts the record ahead");

    by_api_key(&conn, &secret)
        .expect("reads")
        .expect("resolves");

    let ahead: bool = conn
        .query_row(
            "SELECT last_used > datetime('now') FROM api_key",
            [],
            |row| row.get(0),
        )
        .expect("reads");
    assert!(!ahead, "the record was left ahead of the clock");
}

/// §8: `every_library` decides, and the rows name what "only these" sees.
/// A new account sees every library; set to "only these" with no row it sees
/// nothing; a grant written by hand reads back as the directories of the library
/// granted; and set back to every library it sees every library whatever
/// rows it still holds.
///
/// **A grant whose library has no directory is still a grant**: it reads as
/// `Only` with no directory, never as `Every`, which is the widening [`Access`]
/// exists to make unwritable.
#[test]
fn access_is_read_per_user() {
    let library = library();
    let conn = library.conn();
    crate::test_support::plant_root(&conn, 7, "/library");

    assert_eq!(
        access_for(&conn, 1).expect("reads"),
        Access::Every,
        "a new account sees every library"
    );

    conn.execute("UPDATE user SET every_library = 0 WHERE id = 1", [])
        .expect("only these");
    assert_eq!(
        access_for(&conn, 1).expect("reads"),
        Access::roots(Vec::new()),
        "only these, with none named, sees nothing"
    );

    conn.execute(
        "INSERT INTO user_library (user_id, library_id)
         SELECT 1, library_id FROM library_root WHERE root_id = 7",
        [],
    )
    .expect("grant");
    assert_eq!(
        access_for(&conn, 1).expect("reads"),
        Access::Only {
            roots: vec![7],
            libraries: vec![library_of(&conn, 7)],
        }
    );

    conn.execute_batch(
        "DELETE FROM user_library WHERE user_id = 1;
         INSERT INTO library (id, name) VALUES (90, 'Directoryless');
         INSERT INTO user_library (user_id, library_id) VALUES (1, 90);",
    )
    .expect("a grant of a library with no directory, written by hand");
    assert_eq!(
        access_for(&conn, 1).expect("reads"),
        Access::Only {
            roots: Vec::new(),
            libraries: vec![90],
        },
        "a grant that resolves to no directory sees nothing, and is still a grant"
    );

    conn.execute("UPDATE user SET every_library = 1 WHERE id = 1", [])
        .expect("every library");
    assert_eq!(
        access_for(&conn, 1).expect("reads"),
        Access::Every,
        "every library, whatever rows are left"
    );
    assert_eq!(
        access_for(&conn, 999).expect("reads"),
        Access::roots(Vec::new()),
        "an id naming no account sees nothing"
    );
}

/// Reach (overlapping-libraries spec §4): an account granted Manga reaches the
/// directory Kids holds inside Manga's, and so Kids' book; one granted Kids
/// does not reach Manga's directory around it. Each keeps its own grant alone.
#[test]
fn a_grant_reaches_the_directories_nested_in_its_library_and_not_those_around_them() {
    let n = crate::reach::tests::nested_libraries(false);
    let conn = n.library.conn();
    let titles = |access: &Access, reader: i64| -> Vec<String> {
        crate::browse::series(&conn, access, reader, None)
            .expect("lists series")
            .into_iter()
            .map(|card| card.title)
            .collect()
    };

    let manga = access_for(&conn, n.manga_reader).expect("reads");
    assert_eq!(
        manga,
        Access::Only {
            roots: vec![n.m, n.m_kids],
            libraries: vec![n.manga],
        }
    );
    assert_eq!(titles(&manga, n.manga_reader), ["Kids Book", "Manga Book"]);

    let kids = access_for(&conn, n.kids_reader).expect("reads");
    assert_eq!(
        kids,
        Access::Only {
            roots: vec![n.m_kids],
            libraries: vec![n.kids],
        }
    );
    assert_eq!(titles(&kids, n.kids_reader), ["Kids Book"]);
}

/// §5's bootstrap turns on this answer: the claim route is open only while it
/// is false.
///
/// **Role alone is not enough.** Migration 1 seeds `(1, 'local', 'admin')` and
/// migration 4 gives it the locked placeholder, so a fresh library has an admin
/// row and no admin. Reading `role = 'admin'` on its own would close the claim
/// route before anybody could reach it, and the server would be unreachable by
/// its own owner.
#[test]
fn a_locked_admin_does_not_count_as_an_admin_existing() {
    let library = library();
    let conn = library.conn();

    assert!(
        !admin_exists(&conn).expect("reads"),
        "the seeded row has role 'admin' and a locked password; counting it \
         would close the claim route before anyone could use it"
    );

    let phc = credential::hash_password("real").expect("hashes");
    conn.execute("UPDATE user SET password_hash = ?1 WHERE id = 1", [&phc])
        .expect("promotes");
    assert!(admin_exists(&conn).expect("reads"));
}

/// A non-admin with a real password is still not an admin.
///
/// A library somebody has already set up must not be claimable by a stranger,
/// whatever role they set up, so the claim route reads [`is_claimed`] and not
/// `admin_exists`. `a_reader_with_a_password_claims_the_library` is where
/// that lives.
#[test]
fn an_ordinary_user_does_not_count_as_an_admin_existing() {
    let library = library();
    let conn = library.conn();
    let phc = credential::hash_password("reader").expect("hashes");
    conn.execute(
        "INSERT INTO user (name, password_hash, role) VALUES ('reader', ?1, 'user')",
        [&phc],
    )
    .expect("adds a reader");

    assert!(!admin_exists(&conn).expect("reads"));
}

/// §5's real bootstrap gate: **anybody** with a password, of any role, means
/// this library has been set up and the claim route is shut.
#[test]
fn a_reader_with_a_password_claims_the_library() {
    let library = library();
    let conn = library.conn();

    assert!(
        !is_claimed(&conn).expect("reads"),
        "a fresh library holds one locked row and has not been set up"
    );

    add(&conn, "reader", "a password", "user").expect("adds a reader");
    assert!(
        is_claimed(&conn).expect("reads"),
        "an account somebody can log in as means this library has an owner, and \
         the claim route must not still be offering the seeded row to strangers"
    );
    assert!(
        !admin_exists(&conn).expect("reads"),
        "and the two questions really are different, which is what made reading \
         one for the other a hole rather than a tidy-up"
    );
    assert!(
        unclaimed(&conn).is_ok(),
        "the seeded row is still there and still promotable — by the CLI, from \
         the host's own shell, which is the path §5 wants"
    );
}

/// The invariant [`promote`] refuses to break: a library must never end up
/// with nobody who can administer it.
///
/// `promote --role user` on a fresh library would leave nothing for
/// `unclaimed` to find, and [`is_claimed`] true so the claim route refuses too.
#[test]
fn promoting_the_only_account_to_a_reader_is_refused() {
    let library = library();
    let conn = library.conn();

    let refusal = promote(&conn, "alice", "a password", "user").expect_err("refused");
    assert!(
        matches!(&refusal, WriteError::Refused(why) if why.contains("no administrator")),
        "the refusal must say what it is protecting: {refusal:?}"
    );
    assert!(
        !is_claimed(&conn).expect("reads"),
        "a refused promotion must not have written a password"
    );

    // The rule is the invariant rather than the order: with an admin already
    // there, promoting the seeded row to a reader is fine — and that is the
    // real case, since the seeded row carries the pre-A2 notes.
    add(&conn, "boss", "another", "admin").expect("adds an admin");
    let id = promote(&conn, "alice", "a password", "user").expect("now allowed");
    assert_eq!(id, 1, "promotion still reaches the row §5 requires");
}

/// The wider ceiling, and why the pair alone could not be it: the name half is
/// caller-supplied, so a guesser inventing a fresh one every time never
/// approaches [`LOCKOUT_AFTER`], and each of those attempts costs a full argon2
/// verify (`credential::DECOY_HASH`).
#[test]
fn the_address_is_counted_whatever_names_it_offered() {
    let library = library();
    let conn = library.conn();
    let wide = address_key("203.0.113.9");

    // A fresh name every time never trips the pair counter, which is exactly
    // the gap — asserted rather than described, so a change to `attempt_key`
    // that closed it would fail here and say why.
    for n in 0..LOCKOUT_AFTER + 5 {
        let pair = attempt_key("203.0.113.9", &format!("invented-{n}"));
        assert!(!is_locked_out(&conn, &pair).expect("reads"));
        note_failure(&conn, &pair).expect("notes");
        note_failure(&conn, &wide).expect("notes");
    }
    assert!(
        !is_address_locked_out(&conn, &wide).expect("reads"),
        "the wider ceiling has to leave room above one account's allowance, or \
         a household behind one NAT locks itself out"
    );

    for _ in LOCKOUT_AFTER + 5..ADDRESS_LOCKOUT_AFTER {
        note_failure(&conn, &wide).expect("notes");
    }
    assert!(
        is_address_locked_out(&conn, &wide).expect("reads"),
        "an address that has spent {ADDRESS_LOCKOUT_AFTER} attempts must stop \
         buying argon2 verifies, whatever names it was offering"
    );

    // A different address is untouched, which is the whole reason this is keyed
    // on the address rather than counted globally.
    assert!(
        !is_address_locked_out(&conn, &address_key("198.51.100.1")).expect("reads"),
        "one flooding address locked out every other client"
    );
}

/// The two keys share the `login_attempt` table, so they must not be able to
/// name the same row.
#[test]
fn the_wide_key_cannot_collide_with_a_pair() {
    // Whatever name is offered, the pair carries a newline and the address
    // half never can: it is what `limiter_address` renders, an IPv4 address
    // whole or an IPv6 one as its /64. Nor can it hold a space, so a key that
    // holds one is never an address half.
    for address in [limited("203.0.113.9"), limited("2001:db8:1:2::1")] {
        let wide = address_key(&address);
        assert!(!wide.contains('\n'), "{wide:?} holds a newline");
        assert!(!wide.contains(' '), "{wide:?} holds a space");
        for name in ["", address.as_str(), "alice\nbob", "\n"] {
            assert_ne!(attempt_key(&address, name), wide);
        }
    }
}

/// What [`limiter_address`] renders for `address`, written as text.
fn limited(address: &str) -> String {
    limiter_address(address.parse().expect("an address"))
}

/// O278: one host holds a whole IPv6 /64 and can rotate through it, so the
/// /64 is the client; an IPv4 address is one client as it stands.
#[test]
fn the_limiter_keys_an_ipv6_client_by_its_64_and_an_ipv4_one_whole() {
    let rendered = [
        "2001:db8:1:2::1",
        "2001:db8:1:2:ffff:ffff:ffff:ffff",
        "2001:db8:1:3::1",
        "203.0.113.9",
        "203.0.113.10",
    ]
    .map(limited);
    assert_eq!(
        rendered,
        [
            "2001:db8:1:2::/64",
            "2001:db8:1:2::/64",
            "2001:db8:1:3::/64",
            "203.0.113.9",
            "203.0.113.10",
        ]
    );
}

/// O278: a dual-stack listener hands an IPv4 client over as `::ffff:a.b.c.d`.
/// Read as its plain form it shares a key with the same client over IPv4, and
/// two of them do not share `::/64`.
#[test]
fn a_mapped_ipv4_address_is_keyed_as_its_plain_form() {
    let rendered = ["::ffff:203.0.113.9", "::ffff:198.51.100.1"].map(limited);
    assert_eq!(rendered, ["203.0.113.9", "198.51.100.1"]);
}

/// §7: keyed on the **pair**, so one misconfigured OPDS client retrying hard
/// locks out only itself rather than its owner's every device.
#[test]
fn lockout_is_keyed_on_the_pair_not_the_account() {
    let library = library();
    let conn = library.conn();
    let mine = attempt_key("203.0.113.9", "alice");
    let other_device = attempt_key("198.51.100.1", "alice");
    let someone_else = attempt_key("203.0.113.9", "bob");

    for _ in 0..LOCKOUT_AFTER {
        note_failure(&conn, &mine).expect("notes");
    }

    assert!(is_locked_out(&conn, &mine).expect("reads"));
    assert!(
        !is_locked_out(&conn, &other_device).expect("reads"),
        "alice's other device was locked out by this one's failures, which is \
         the outcome §7 keys on the pair to avoid"
    );
    assert!(!is_locked_out(&conn, &someone_else).expect("reads"));
}

/// One below the threshold is not locked out, so the boundary is where it says
/// it is rather than one either side.
#[test]
fn the_threshold_is_where_it_says_it_is() {
    let library = library();
    let conn = library.conn();
    let key = attempt_key("203.0.113.9", "alice");

    for _ in 0..LOCKOUT_AFTER - 1 {
        note_failure(&conn, &key).expect("notes");
    }
    assert!(!is_locked_out(&conn, &key).expect("reads"));

    let count = note_failure(&conn, &key).expect("notes");
    assert_eq!(count, LOCKOUT_AFTER);
    assert!(is_locked_out(&conn, &key).expect("reads"));
}

/// A success forgets the failures, so two typos followed by the right password
/// leave nothing behind to accumulate against the next mistake.
#[test]
fn succeeding_clears_the_count() {
    let library = library();
    let conn = library.conn();
    let key = attempt_key("203.0.113.9", "alice");
    for _ in 0..LOCKOUT_AFTER {
        note_failure(&conn, &key).expect("notes");
    }
    assert!(is_locked_out(&conn, &key).expect("reads"));

    clear_failures(&conn, &key).expect("clears");
    assert!(!is_locked_out(&conn, &key).expect("reads"));
}

/// A window that has lapsed starts the count again rather than adding to it,
/// which is what makes this a rate limit rather than a permanent ban after ten
/// mistakes spread over a year.
#[test]
fn a_lapsed_window_starts_over() {
    let library = library();
    let conn = library.conn();
    let key = attempt_key("203.0.113.9", "alice");
    conn.execute(
        "INSERT INTO login_attempt (key, window_start, count)
         VALUES (?1, datetime('now', '-1 day'), 99)",
        [&key],
    )
    .expect("plants a stale window");

    assert!(
        !is_locked_out(&conn, &key).expect("reads"),
        "a window from yesterday still counted"
    );
    let count = note_failure(&conn, &key).expect("notes");
    assert_eq!(
        count, 1,
        "the stale count was added to rather than replaced"
    );
}

/// The key joins on a character neither half can contain, so two different
/// pairs cannot collide on one row.
#[test]
fn the_key_cannot_be_confused_between_pairs() {
    assert_ne!(
        attempt_key("10.0.0.1", "alice"),
        attempt_key("10.0.0.1alice", "")
    );
    assert_ne!(attempt_key("10.0.0.1", "a"), attempt_key("10.0.0.1", "a "));
}

/// A long name's key holds a digest of it: as short however long the name,
/// still one key per name, and never the key of a name written whole.
#[test]
fn a_long_name_is_keyed_by_its_digest_and_a_short_one_as_given() {
    let address = "203.0.113.9";
    let longest_whole = "a".repeat(ATTEMPT_NAME_BYTES);
    assert_eq!(
        attempt_key(address, &longest_whole),
        format!("{address}\n{longest_whole}"),
        "a name of {ATTEMPT_NAME_BYTES} bytes is written whole"
    );

    let long = "a".repeat(2 * 1024 * 1024);
    let key = attempt_key(address, &long);
    assert_eq!(
        key.len(),
        address.len() + 1 + "sha256:".len() + 64,
        "the key of a 2 MB name"
    );
    assert_eq!(
        key,
        attempt_key(address, &long),
        "one name must keep one key, or its failures would never add up"
    );
    assert_ne!(
        key,
        attempt_key(address, &format!("{long}b")),
        "two long names that begin alike share a key"
    );
    assert_ne!(
        attempt_key(address, &format!("{longest_whole}a")),
        attempt_key(address, &format!("{longest_whole}b")),
        "the first names past the limit share a key"
    );
    let named_for_the_digest = key.split_once('\n').expect("a pair's key").1;
    assert_ne!(
        attempt_key(address, named_for_the_digest),
        key,
        "an account named for a long name's digest shares its key"
    );
}

/// O279: an account's wrong passwords sound the alarm once a window, at the
/// thirtieth, and lapse with the window as the limiter's keys do.
#[test]
fn the_alarm_sounds_once_at_the_thirtieth_wrong_password_in_a_window() {
    let library = library();
    let conn = library.conn();

    let sounded: Vec<i64> = (1..=31)
        .filter(|_| note_account_failure(&conn, 7).expect("notes"))
        .collect();
    assert_eq!(
        sounded,
        [30],
        "the failures, counted from 1, that answered true"
    );
    assert_eq!(account_failures(&conn, 7).expect("reads"), 31);
    assert_eq!(
        account_failures(&conn, 8).expect("reads"),
        0,
        "another account's count"
    );

    conn.execute(
        "UPDATE login_attempt SET window_start = datetime('now', '-16 minutes')
          WHERE key = ?1",
        [account_key(7)],
    )
    .expect("ages the window");
    assert_eq!(
        account_failures(&conn, 7).expect("reads"),
        0,
        "a lapsed window still counted"
    );
    assert!(
        !note_account_failure(&conn, 7).expect("notes"),
        "the first failure of a fresh window sounded"
    );
    assert_eq!(account_failures(&conn, 7).expect("reads"), 1);
}

/// The account's key shares `login_attempt` with the pair and the address keys,
/// so it must name none of their rows.
#[test]
fn the_account_key_cannot_collide_with_a_pair_or_an_address() {
    let key = account_key(1);
    assert!(!key.contains('\n'), "{key:?} holds a newline");
    assert!(key.contains(' '), "{key:?} holds no space");
    for address in [
        limited("203.0.113.9"),
        limited("2001:db8:1:2::1"),
        limited("::ffff:203.0.113.9"),
    ] {
        assert!(!address.contains(' '), "{address:?} holds a space");
        assert_ne!(address_key(&address), key);
        for name in ["", "1", "account 1", key.as_str(), "\n"] {
            assert_ne!(attempt_key(&address, name), key);
        }
    }
}

/// The password change's key names no row a sign-in, an address or the alarm
/// can, and tells one account and one address from another.
#[test]
fn the_password_change_key_is_no_other_counters() {
    let address = limited("203.0.113.9");
    let key = password_change_key(&address, 1);
    let spelled = key.replace(&format!(" {address}"), "");
    for other in [address.clone(), limited("2001:db8:1:2::1"), String::new()] {
        for name in ["", "1", "  change-password 1", key.as_str(), &spelled, "\n"] {
            assert_ne!(attempt_key(&other, name), key, "a sign-in as {name:?}");
        }
        assert_ne!(address_key(&other), key);
    }
    assert!(!key.contains('\n'), "{key:?} holds a pair's newline");
    assert!(key.contains(' '), "{key:?} holds no space, as an address");
    for id in [1, 11, 2] {
        assert_ne!(account_key(id), key);
    }
    assert_ne!(password_change_key(&address, 11), key);
    assert_ne!(password_change_key(&limited("203.0.113.90"), 1), key);
}

/// New visitors are counted apart from every kind of failed sign-in, so
/// neither spends the other's allowance.
#[test]
fn the_visit_key_is_no_other_counters() {
    let address = limited("203.0.113.9");
    let key = visit_key(&address);
    let spelled = key.replace(&format!(" {address}"), "");
    for other in [address.clone(), limited("2001:db8:1:2::1"), String::new()] {
        for name in ["", "visit", key.as_str(), &spelled, "\n"] {
            assert_ne!(attempt_key(&other, name), key, "a sign-in as {name:?}");
        }
        assert_ne!(address_key(&other), key);
        for id in [1, 11, 2] {
            assert_ne!(password_change_key(&other, id), key);
        }
    }
    assert!(!key.contains('\n'), "{key:?} holds a pair's newline");
    assert!(key.contains(' '), "{key:?} holds no space, as an address");
    for id in [1, 11, 2] {
        assert_ne!(account_key(id), key);
    }
    assert_ne!(visit_key(&limited("203.0.113.90")), key);
}

/// **§5's constraint, and the one this whole command exists to satisfy.**
///
/// "Whichever path runs, it must promote that row — same `user.id` — and not
/// insert a new one. Inserting would orphan everything recorded between A and A2
/// on an account nobody can log in as, and the loss would be silent, because the
/// reader would simply show an empty library and a fresh position."
#[test]
fn promotion_reaches_the_seeded_row_and_keeps_what_hangs_off_it() {
    let library = library();
    let conn = library.conn();
    let work_id = a_work(&conn);
    crate::state::put_notes(
        &conn,
        work_id,
        1,
        &crate::Notes {
            taiyaku_notes: crate::NOTES_VERSION,
            work: "t".to_string(),
            notes: vec![crate::Note {
                text: None,
                id: "01HBEFORE".to_string(),
                edition: "raw".to_string(),
                slot: 0,
                region: None,
                color: None,
                body: "written before there was a login".to_string(),
                created: "2026-08-18T00:00:00Z".to_string(),
                updated: "2026-08-18T00:00:00Z".to_string(),
                stale: false,
                at: None,
            }],
        },
    )
    .expect("a note from before A2");
    crate::state::put_progress(
        &conn,
        work_id,
        1,
        &crate::Progress {
            edition: "raw".to_string(),
            slot: 42,
        },
    )
    .expect("a position from before A2");

    let id = promote(&conn, "davey", "a password", "admin").expect("promotes");

    let accounts: i64 = conn
        .query_row("SELECT COUNT(*) FROM user", [], |row| row.get(0))
        .expect("counts");
    assert_eq!(
        accounts, 1,
        "promotion inserted a second row instead of promoting the seeded one"
    );
    assert_eq!(
        id, 1,
        "the id moved, and every note and position hangs off it"
    );

    let (name, hash): (String, String) = conn
        .query_row("SELECT name, password_hash FROM user", [], |row| {
            Ok((row.get(0)?, row.get(1)?))
        })
        .expect("reads");
    assert_eq!(name, "davey");
    assert!(credential::verify_password_in(
        &mut credential::WorkingMemory::new(),
        "a password",
        &hash
    ));

    let note: String = conn
        .query_row("SELECT body FROM note WHERE user_id = 1", [], |row| {
            row.get(0)
        })
        .expect("the note survived");
    assert_eq!(note, "written before there was a login");
    let slot: i64 = conn
        .query_row("SELECT slot FROM progress WHERE user_id = 1", [], |row| {
            row.get(0)
        })
        .expect("the position survived");
    assert_eq!(slot, 42);
}

/// Promoting twice is refused rather than silently renaming the first account —
/// the second call has no unclaimed row to reach, and guessing which existing
/// account was meant is not something to infer.
#[test]
fn there_is_nothing_to_promote_twice() {
    let library = library();
    let conn = library.conn();
    promote(&conn, "davey", "a password", "admin").expect("promotes");

    let refused = promote(&conn, "someone-else", "another", "admin").expect_err("refuses");
    assert!(
        matches!(&refused, WriteError::Refused(why) if why.contains("already has a password")),
        "{refused:?}"
    );
    assert!(
        refused.to_string().contains("user add"),
        "the refusal must name the command that does what was wanted: {refused}"
    );
}

/// An account claimed since it was found unclaimed is refused to the later
/// claim, and keeps the name and the password of the first.
#[test]
fn an_account_claimed_meanwhile_is_not_claimed_again() {
    let library = library();
    let conn = library.conn();
    let found = unclaimed(&conn).expect("the seeded account");
    let (id, phc) = claim(&conn, "davey", "a password").expect("claims");
    assert_eq!(id, found);

    let refused = take_unclaimed(&conn, found, "someone-else", "another hash", "admin");

    assert!(
        matches!(&refused, Err(WriteError::Refused(why)) if why.contains("already has a password")),
        "{refused:?}"
    );
    let (kept, stored) = by_name(&conn, "davey")
        .expect("reads")
        .expect("still there");
    assert_eq!((kept.id, stored), (id, phc));
}

/// [`unclaimed`] answers the seeded account on a fresh library and nothing
/// once it is promoted: the CLI asks it before the prompt, so an answer here
/// for a claimed library has a person type a password twice for nothing.
#[test]
fn unclaimed_finds_nothing_once_the_seeded_account_is_promoted() {
    let library = library();
    let conn = library.conn();
    assert_eq!(unclaimed(&conn), Ok(1));

    promote(&conn, "davey", "a password", "admin").expect("promotes");

    assert_eq!(unclaimed(&conn), Err(NOTHING_TO_PROMOTE.to_string()));
}

#[test]
fn a_second_account_is_added_beside_the_first() {
    let library = library();
    let conn = library.conn();
    promote(&conn, "davey", "a password", "admin").expect("promotes");

    let id = add(&conn, "alex", "theirs", "user").expect("adds");
    assert_ne!(id, 1);
    assert_eq!(id_of(&conn, "alex").expect("reads"), Some(id));

    let taken = add(&conn, "alex", "again", "user").expect_err("refuses a duplicate name");
    assert!(taken.contains("alex"), "{taken}");
}

/// [`crate::has_no_address`]: an account's page is at its name, and no page
/// address holds `.`.
#[test]
fn an_account_is_not_made_called_one_dot() {
    let library = library();
    let conn = library.conn();
    assert_eq!(
        add(&conn, ".", "theirs", "user"),
        Err(crate::NO_ADDRESS.to_string())
    );
    assert_eq!(id_of(&conn, ".").expect("reads"), None, "nothing was made");
}

#[test]
fn an_account_is_not_made_called_two_dots() {
    let library = library();
    let conn = library.conn();
    assert_eq!(
        add(&conn, "..", "theirs", "user"),
        Err(crate::NO_ADDRESS.to_string())
    );
    assert_eq!(id_of(&conn, "..").expect("reads"), None, "nothing was made");
}

/// An account's page is at its name, and an empty name has no address: the
/// table's own is all `/config/users/` reaches.
#[test]
fn an_account_is_not_made_with_an_empty_name() {
    let library = library();
    let conn = library.conn();
    assert_eq!(add(&conn, "", "theirs", "user"), Err(NO_NAME.to_string()));
    assert_eq!(id_of(&conn, "").expect("reads"), None, "nothing was made");
}

/// Only `.` and `..` exactly. An account's name is stored as written, so `. `
/// keeps its space, and its address is no dot segment.
#[test]
fn an_account_is_made_with_any_other_name_of_dots() {
    let library = library();
    let conn = library.conn();
    for name in ["...", ". ", ".a", "a.b"] {
        let id = add(&conn, name, "theirs", "user").expect(name);
        assert_eq!(id_of(&conn, name).expect("reads"), Some(id), "{name:?}");
    }
}

/// `user.name`'s `UNIQUE` refusing the promotion is the caller's mistake, not
/// a store fault, and the seeded account is left to claim.
#[test]
fn promoting_to_a_name_another_account_holds_is_the_callers_mistake() {
    let library = library();
    let conn = library.conn();
    add(&conn, "alice", "theirs", "admin").expect("adds");

    let refused = promote(&conn, "alice", "a password", "admin").expect_err("refuses");
    assert!(
        matches!(&refused, WriteError::Unusable(why) if why.contains("`alice`")),
        "{refused:?}"
    );
    assert_eq!(
        unclaimed(&conn),
        Ok(1),
        "the seeded account is still unclaimed"
    );
}

#[test]
fn promoting_with_an_empty_password_is_the_callers_mistake() {
    let library = library();
    let conn = library.conn();
    let refused = promote(&conn, "davey", "", "admin").expect_err("refuses");
    assert!(
        matches!(&refused, WriteError::Unusable(why) if why.contains("empty password")),
        "{refused:?}"
    );
    assert_eq!(
        unclaimed(&conn),
        Ok(1),
        "the seeded account is still unclaimed"
    );
}

/// The claim names the seeded account, so it refuses the names an account is
/// not made with, and leaves the account there to claim.
#[test]
fn an_account_is_not_claimed_under_a_dot_name() {
    let library = library();
    let conn = library.conn();
    for name in [".", ".."] {
        assert_eq!(
            promote(&conn, name, "a password", "admin"),
            Err(WriteError::Unusable(crate::NO_ADDRESS.to_string())),
            "{name:?}"
        );
    }
    assert_eq!(
        unclaimed(&conn),
        Ok(1),
        "the seeded account is still unclaimed"
    );
}

#[test]
fn an_account_is_not_claimed_under_an_empty_name() {
    let library = library();
    let conn = library.conn();
    assert_eq!(
        promote(&conn, "", "a password", "admin"),
        Err(WriteError::Unusable(NO_NAME.to_string()))
    );
    assert_eq!(
        unclaimed(&conn),
        Ok(1),
        "the seeded account is still unclaimed"
    );
}

#[test]
fn an_account_is_not_renamed_to_a_dot_name() {
    let library = claimed_library();
    let conn = library.conn();
    let alex = add(&conn, "alex", "theirs", "user").expect("adds");
    for name in [".", ".."] {
        let patch = Patch {
            name: Some(name.to_string()),
            can_download: Some(false),
            ..Patch::default()
        };
        assert_eq!(
            update(&conn, alex, &patch, Some(1)),
            Err(WriteError::Unusable(crate::NO_ADDRESS.to_string())),
            "{name:?}"
        );
    }
    let kept = by_id(&conn, alex).expect("reads").expect("still there");
    assert_eq!(kept.name, "alex");
    assert!(
        kept.can_download,
        "a refused patch wrote none of its fields"
    );
}

#[test]
fn an_account_is_not_renamed_to_an_empty_name() {
    let library = claimed_library();
    let conn = library.conn();
    let alex = add(&conn, "alex", "theirs", "user").expect("adds");
    let patch = Patch {
        name: Some(String::new()),
        can_download: Some(false),
        ..Patch::default()
    };
    assert_eq!(
        update(&conn, alex, &patch, Some(1)),
        Err(WriteError::Unusable(NO_NAME.to_string()))
    );
    let kept = by_id(&conn, alex).expect("reads").expect("still there");
    assert_eq!(kept.name, "alex");
    assert!(
        kept.can_download,
        "a refused patch wrote none of its fields"
    );
}

/// A taken account name refused in the words `libraries::rename` gives a
/// taken library name, which the Configuration pages also draw as the name
/// is typed, rather than in SQLite's report of the constraint.
const TAKEN_ALEX: &str = "an account is already called `alex`";

/// `add` refuses a name another account holds exactly as written; one that
/// differs only in case is another account's.
#[test]
fn an_account_is_not_added_under_a_name_another_holds() {
    let library = claimed_library();
    let conn = library.conn();
    add(&conn, "alex", "theirs", "user").expect("adds");
    assert_eq!(
        add(&conn, "alex", "again", "user"),
        Err(TAKEN_ALEX.to_string())
    );
    add(&conn, "Alex", "theirs", "user").expect("another case is another name");
}

#[test]
fn an_account_is_not_claimed_under_a_name_another_holds() {
    let library = library();
    let conn = library.conn();
    add(&conn, "alex", "theirs", "user").expect("adds");
    assert_eq!(
        promote(&conn, "alex", "a password", "admin"),
        Err(WriteError::Unusable(TAKEN_ALEX.to_string()))
    );
}

#[test]
fn an_account_is_not_renamed_to_a_name_another_holds() {
    let library = claimed_library();
    let conn = library.conn();
    add(&conn, "alex", "theirs", "user").expect("adds");
    let sam = add(&conn, "sam", "theirs", "user").expect("adds");
    let patch = Patch {
        name: Some("alex".to_string()),
        can_download: Some(false),
        ..Patch::default()
    };
    assert_eq!(
        update(&conn, sam, &patch, Some(1)),
        Err(WriteError::Unusable(TAKEN_ALEX.to_string()))
    );
    let kept = by_id(&conn, sam).expect("reads").expect("still there");
    assert_eq!(kept.name, "sam");
    assert!(
        kept.can_download,
        "a refused patch wrote none of its fields"
    );
}

/// [`check_name`] refuses each name [`add`] and [`promote`] refuse, in their
/// words, for either: the CLI asks it before reading a password, so a name it
/// lets through costs the person the secret typed for a write that refuses.
#[test]
fn check_name_refuses_each_name_the_writers_refuse() {
    let library = library();
    let conn = library.conn();
    add(&conn, "alex", "theirs", "user").expect("adds");
    for keeping in [None, Some(1)] {
        for (name, why) in [
            (".", crate::NO_ADDRESS),
            ("..", crate::NO_ADDRESS),
            ("", NO_NAME),
            ("alex", TAKEN_ALEX),
        ] {
            assert_eq!(
                check_name(&conn, name, keeping),
                Err(WriteError::Unusable(why.to_string())),
                "{name:?}, keeping {keeping:?}"
            );
        }
        assert_eq!(check_name(&conn, "sam", keeping), Ok(()), "{keeping:?}");
    }
}

/// The account a promotion reaches holds its own name, and keeping it is no
/// clash; to [`add`], which reaches no account, the same name is taken.
#[test]
fn check_name_lets_the_account_it_keeps_keep_its_own_name() {
    let library = library();
    let conn = library.conn();
    let seeded = by_id(&conn, 1).expect("reads").expect("seeded").name;

    assert_eq!(check_name(&conn, &seeded, Some(1)), Ok(()));
    assert_eq!(
        check_name(&conn, &seeded, None),
        Err(WriteError::Unusable(taken(&seeded)))
    );
}

/// A write to `user` that fails on anything but `UNIQUE` is not a taken name:
/// told so, a person would try another name when no name would do. The fault
/// is a trigger's `RAISE(ABORT)`, a constraint failure of another kind.
#[test]
fn a_failed_account_write_is_not_answered_as_a_taken_name() {
    let library = library();
    let conn = library.conn();
    conn.execute_batch(
        "CREATE TRIGGER insert_fault BEFORE INSERT ON user \
         BEGIN SELECT RAISE(ABORT, 'a simulated store fault'); END; \
         CREATE TRIGGER update_fault BEFORE UPDATE ON user \
         BEGIN SELECT RAISE(ABORT, 'a simulated store fault'); END;",
    )
    .expect("installs the triggers");

    assert_eq!(
        add(&conn, "alex", "theirs", "user"),
        Err("adding the account `alex`: a simulated store fault".to_string())
    );
    assert_eq!(
        promote(&conn, "davey", "a password", "admin"),
        Err(WriteError::Failed(
            "promoting account 1 to `davey`: a simulated store fault".to_string()
        ))
    );
    let patch = Patch {
        name: Some("sam".to_string()),
        ..Patch::default()
    };
    assert_eq!(
        update(&conn, 1, &patch, None),
        Err(WriteError::Unusable(
            "updating account 1, name `sam`: a simulated store fault".to_string()
        ))
    );
}

/// §4: changing a password ends the account's other sessions and keeps the one
/// making the change — and leaves API keys alone.
#[test]
fn changing_a_password_ends_the_other_sessions_only() {
    let library = library();
    let conn = library.conn();
    promote(&conn, "davey", "first", "admin").expect("promotes");
    let mine = credential::mint_token();
    let theirs = credential::mint_token();
    open_session(&conn, 1, &mine, None, None).expect("opens");
    open_session(&conn, 1, &theirs, None, None).expect("opens");
    let key = create_key(&conn, 1, "phone").expect("creates a key");

    let ended = set_password(&conn, 1, "second", Some(&mine)).expect("changes");
    assert_eq!(ended, 1);
    assert!(session_owner(&conn, &mine).expect("reads").is_some());
    assert!(session_owner(&conn, &theirs).expect("reads").is_none());
    assert!(
        by_api_key(&conn, &key).expect("reads").is_some(),
        "rotating a password must not silently break every reader in the house"
    );

    let (_, phc) = by_name(&conn, "davey").expect("reads").expect("exists");
    assert!(credential::verify_password_in(
        &mut credential::WorkingMemory::new(),
        "second",
        &phc
    ));
    assert!(!credential::verify_password_in(
        &mut credential::WorkingMemory::new(),
        "first",
        &phc
    ));
}

/// §4: a password change that cannot end the sessions it was made to end is
/// no change. With the store refusing the delete, the old password still
/// stands and so does every session, whether the change keeps one session or
/// none: set apart from the delete, the new password would be committed beside
/// the sessions and the caller told that the change had failed.
#[test]
fn a_password_change_that_cannot_end_the_sessions_changes_nothing() {
    let library = library();
    let conn = library.conn();
    promote(&conn, "davey", "first", "admin").expect("promotes");
    let mine = credential::mint_token();
    let theirs = credential::mint_token();
    open_session(&conn, 1, &mine, None, None).expect("opens");
    open_session(&conn, 1, &theirs, None, None).expect("opens");
    let (_, before) = by_name(&conn, "davey").expect("reads").expect("exists");
    conn.execute_batch(
        "CREATE TRIGGER a_session_fault BEFORE DELETE ON session
         BEGIN SELECT RAISE(ABORT, 'a planted store fault'); END;",
    )
    .expect("plants the fault");

    for keep in [Some(mine.as_str()), None] {
        let refused = set_password(&conn, 1, "second", keep).expect_err("the delete is refused");
        assert!(refused.contains("a planted store fault"), "{refused}");

        let (_, after) = by_name(&conn, "davey").expect("reads").expect("exists");
        assert_eq!(
            after, before,
            "keeping {keep:?}: the password changed though its sessions could not be ended"
        );
        assert_eq!(
            sessions_of(&conn, 1, None).expect("lists").len(),
            2,
            "keeping {keep:?}: the sessions left"
        );
        assert!(conn.is_autocommit(), "keeping {keep:?}: a scope left open");
    }
}

/// A session is opened over the hash that was verified and no other: not one
/// since replaced, though by the same password, nor a removed account's.
#[test]
fn a_session_opens_only_over_the_hash_that_was_verified() {
    let library = library();
    let conn = library.conn();
    let alex = add(&conn, "alex", "theirs", "user").expect("adds");
    let hash = || by_name(&conn, "alex").expect("reads").expect("exists").1;
    let verified = hash();
    let opened = |id: i64, verified: &str| {
        open_verified_session(&conn, id, verified, &credential::mint_token(), None, None)
            .expect("the store is well")
    };

    assert!(opened(alex, &verified), "nothing has changed");
    set_password(&conn, alex, "theirs", None).expect("resets to the same password");
    assert!(!opened(alex, &verified), "over a hash since replaced");
    assert!(!opened(1, &hash()), "over another account's hash");
    assert!(sessions_of(&conn, alex, None).expect("lists").is_empty());

    let last = hash();
    remove(&conn, alex).expect("removes");
    assert!(!opened(alex, &last), "for an account that is gone");
}

/// [`create_key_while`] with a session mints only while that session is this
/// account's and open.
#[test]
fn a_key_is_created_only_while_the_session_that_asked_is_open() {
    let library = library();
    let conn = library.conn();
    let alex = add(&conn, "alex", "theirs", "user").expect("adds");
    let created = |id: i64, token: &str| {
        create_key_while(&conn, id, "phone", &Shown::Session(token.to_string()))
            .expect("the store is well")
    };
    let sign_in = || {
        let token = credential::mint_token();
        open_session(&conn, alex, &token, None, None).expect("opens");
        token
    };

    let token = sign_in();
    let secret = created(alex, &token).expect("the session is open");
    assert_eq!(
        by_api_key(&conn, &secret).expect("reads").map(|a| a.id),
        Some(alex),
        "whose key it is"
    );
    assert!(created(1, &token).is_none(), "by another account's session");
    assert!(
        created(alex, &credential::mint_token()).is_none(),
        "by a session nobody opened"
    );

    set_password(&conn, alex, "reset", None).expect("resets");
    assert!(
        created(alex, &token).is_none(),
        "by a session a reset ended"
    );

    let lapsed = sign_in();
    conn.execute(
        "UPDATE session SET expires = datetime('now', '-1 minutes')",
        [],
    )
    .expect("ages it");
    assert!(created(alex, &lapsed).is_none(), "by an expired session");
    assert_eq!(keys_of(&conn, alex).expect("lists").len(), 1);
    assert!(keys_of(&conn, 1).expect("lists").is_empty());
}

/// What let a request in prints as its kind alone.
#[test]
fn what_a_request_showed_prints_neither_the_token_nor_the_hash() {
    let shown = [
        Shown::Session("a token".to_string()),
        Shown::Password("a hash".to_string()),
    ];
    assert_eq!(format!("{shown:?}"), "[Session(..), Password(..)]");
}

/// [`create_key_while`] with a password mints only while the account holds the
/// hash it verified against.
#[test]
fn a_key_is_created_only_over_the_hash_that_was_verified() {
    let library = library();
    let conn = library.conn();
    let alex = add(&conn, "alex", "theirs", "user").expect("adds");
    let verified = by_name(&conn, "alex").expect("reads").expect("exists").1;
    let created = |id: i64| {
        create_key_while(&conn, id, "phone", &Shown::Password(verified.clone()))
            .expect("the store is well")
            .is_some()
    };

    assert!(created(alex), "nothing has changed");
    assert!(!created(1), "over another account's hash");
    set_password(&conn, alex, "theirs", None).expect("resets to the same password");
    assert!(!created(alex), "over a hash since replaced");
    remove(&conn, alex).expect("removes");
    assert!(!created(alex), "for an account that is gone");
    assert!(keys_of(&conn, 1).expect("lists").is_empty());
}

/// [`as_administrator`] runs its write only for an administrator whose session is
/// open or whose hash is the one verified, and says a lapsed sign-in before a
/// lost role.
#[test]
fn a_caller_writes_only_while_its_sign_in_stands_and_it_administers() {
    let library = claimed_library();
    let conn = library.conn();
    let alex = add(&conn, "alex", "theirs", "admin").expect("adds");
    let hash = || by_name(&conn, "alex").expect("reads").expect("exists").1;
    let sign_in = || {
        let token = credential::mint_token();
        open_session(&conn, alex, &token, None, None).expect("opens");
        token
    };
    let session = |token: &str| Shown::Session(token.to_string());
    let answer = |id: i64, shown: Shown, what: &str| {
        let mut ran = false;
        let answer = as_administrator(&conn, &Caller { id, shown }, || {
            ran = true;
            Ok(())
        });
        assert_eq!(ran, answer.is_ok(), "{what}: whether the write ran");
        assert!(conn.is_autocommit(), "{what}: a scope left open");
        answer
    };
    let (open, verified) = (sign_in(), hash());

    for (what, id, shown, expected) in [
        ("an open session", alex, session(&open), Ok(())),
        (
            "the verified hash",
            alex,
            Shown::Password(verified.clone()),
            Ok(()),
        ),
        (
            "another account's session",
            1,
            session(&open),
            Err(WriteError::SignedOut),
        ),
        (
            "another account's hash",
            1,
            Shown::Password(verified.clone()),
            Err(WriteError::SignedOut),
        ),
        (
            "a session nobody opened",
            alex,
            session("never opened"),
            Err(WriteError::SignedOut),
        ),
    ] {
        assert_eq!(answer(id, shown, what), expected, "{what}");
    }

    let lapsed = sign_in();
    conn.execute(
        "UPDATE session SET expires = datetime('now', '-1 minutes') WHERE token_sha256 = ?1",
        [credential::token_sha256(&lapsed)],
    )
    .expect("ages it");
    let what = "an expired session";
    assert_eq!(
        answer(alex, session(&lapsed), what),
        Err(WriteError::SignedOut),
        "{what}"
    );

    let reader = Patch {
        role: Some("user".to_string()),
        ..Patch::default()
    };
    update(&conn, alex, &reader, None).expect("demotes");
    for (what, shown, expected) in [
        (
            "a demoted account's session",
            session(&open),
            WriteError::NotAdministrator,
        ),
        (
            "a demoted account's hash",
            Shown::Password(verified.clone()),
            WriteError::NotAdministrator,
        ),
        (
            "a demoted account's expired session",
            session(&lapsed),
            WriteError::SignedOut,
        ),
    ] {
        assert_eq!(answer(alex, shown, what), Err(expected), "{what}");
    }

    remove(&conn, alex).expect("removes");
    let what = "an account that is gone";
    assert_eq!(
        answer(alex, Shown::Password(verified), what),
        Err(WriteError::SignedOut),
        "{what}"
    );
}

/// A password that cannot be hashed is refused before the caller is asked
/// about, so no argon2 runs under the store's write lock.
#[test]
fn a_callers_password_is_hashed_before_the_caller_is_asked_about() {
    let library = claimed_library();
    let conn = library.conn();
    let reader = add(&conn, "sam", "theirs", "user").expect("adds");
    let lapsed = Caller {
        id: 1,
        shown: Shown::Password("another hash".to_string()),
    };
    let added = add_as(&conn, &lapsed, "alex", "", "user");
    assert!(matches!(added, Err(WriteError::Unusable(_))), "{added:?}");
    let patch = Patch {
        password: Some(String::new()),
        ..Patch::default()
    };
    let updated = update_as(&conn, &lapsed, reader, &patch);
    assert!(
        matches!(updated, Err(WriteError::Unusable(_))),
        "{updated:?}"
    );
}

/// [`as_administrator`] holds the store's write lock from before it asks about
/// the caller until its write is committed, and a write that refuses leaves
/// nothing behind.
#[test]
fn a_caller_is_asked_about_under_the_lock_its_write_holds() {
    let dir = crate::tests::tempdir("account-as-administrator");
    let path = dir.join("library.db");
    let library = Library::open(&path).expect("creates the store");
    let conn = library.conn();
    conn.execute(
        "UPDATE user SET password_hash = 'verified' WHERE id = 1",
        [],
    )
    .expect("sets the hash");
    let caller = |verified: &str| Caller {
        id: 1,
        shown: Shown::Password(verified.to_string()),
    };
    let other = rusqlite::Connection::open(&path).expect("another connection");
    for each in [&*conn, &other] {
        each.busy_timeout(std::time::Duration::ZERO)
            .expect("sets the timeout");
    }

    let refused = as_administrator(&conn, &caller("verified"), || {
        assert!(
            other
                .execute("UPDATE user SET password_hash = 'reset' WHERE id = 1", [])
                .is_err(),
            "a reset went through between the check and the write"
        );
        conn.execute("UPDATE user SET name = 'renamed' WHERE id = 1", [])
            .expect("writes");
        Err::<(), _>(WriteError::Refused("on second thoughts".to_string()))
    });
    assert_eq!(
        refused,
        Err(WriteError::Refused("on second thoughts".to_string()))
    );
    let name = by_id(&conn, 1).expect("reads").expect("exists").name;
    assert_eq!(name, "local", "a refused write left its rename");

    other
        .execute_batch("BEGIN IMMEDIATE")
        .expect("takes the write lock");
    let locked = as_administrator(&conn, &caller("replaced"), || Ok(()));
    other.execute_batch("ROLLBACK").expect("releases the lock");
    assert!(
        matches!(locked, Err(WriteError::Failed(_))),
        "asked about the caller without the lock: {locked:?}"
    );
}

/// [`change_password`] writes only over the hash that was verified: over any
/// other, the password and the sessions are left as they were.
#[test]
fn a_password_is_changed_only_over_the_hash_that_was_verified() {
    let library = library();
    let conn = library.conn();
    let alex = add(&conn, "alex", "theirs", "user").expect("adds");
    let hash = || by_name(&conn, "alex").expect("reads").expect("exists").1;
    let verified = hash();
    let next = credential::hash_password("next").expect("hashes");
    let (mine, other) = (credential::mint_token(), credential::mint_token());
    let sign_in = || {
        for token in [&mine, &other] {
            open_session(&conn, alex, token, None, None).expect("opens");
        }
    };

    set_password(&conn, alex, "reset", None).expect("resets");
    let reset = hash();
    sign_in();
    assert_eq!(
        change_password(&conn, alex, &verified, &next, Some(&mine)),
        Ok(false)
    );
    assert_eq!(hash(), reset, "a reset was overwritten");
    assert_eq!(sessions_of(&conn, alex, None).expect("lists").len(), 2);
    assert!(conn.is_autocommit(), "a refused change left a scope open");

    assert_eq!(
        change_password(&conn, alex, &reset, &next, Some(&mine)),
        Ok(true)
    );
    assert_eq!(hash(), next);
    assert!(session_owner(&conn, &mine).expect("reads").is_some());
    assert!(session_owner(&conn, &other).expect("reads").is_none());
}

/// An admin resetting somebody else's password ends every session that account
/// has, because there is no "current" one to keep.
#[test]
fn resetting_someone_elses_password_ends_all_of_their_sessions() {
    let library = library();
    let conn = library.conn();
    let alex = add(&conn, "alex", "theirs", "user").expect("adds");
    open_session(&conn, alex, &credential::mint_token(), None, None).expect("opens");
    open_session(&conn, alex, &credential::mint_token(), None, None).expect("opens");

    let ended = set_password(&conn, alex, "reset by an admin", None).expect("resets");
    assert_eq!(ended, 2);
}

/// A key is returned once and stored hashed — the row holds only the hash, so
/// there is nothing to show a second time even by mistake.
#[test]
fn a_created_key_is_returned_once_and_stored_hashed() {
    let library = library();
    let conn = library.conn();
    let secret = create_key(&conn, 1, "phone").expect("creates");
    assert!(secret.starts_with(credential::API_KEY_PREFIX));

    let stored: String = conn
        .query_row("SELECT secret_sha256 FROM api_key", [], |row| row.get(0))
        .expect("reads");
    assert_ne!(stored, secret, "the raw key reached the database");
    assert_eq!(stored, credential::token_sha256(&secret));

    let listed = keys_of(&conn, 1).expect("lists");
    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0].name, "phone");
    assert!(
        listed[0].last_used.is_none(),
        "a key nobody has used has no last_used"
    );

    assert!(revoke_key(&conn, 1, listed[0].id).expect("revokes"));
    assert!(!revoke_key(&conn, 1, listed[0].id).expect("revoking twice is not an error"));
    assert!(by_api_key(&conn, &secret).expect("reads").is_none());
}

/// The listing says which accounts can actually log in, because a row still
/// holding the locked placeholder has no other sign of it.
#[test]
fn the_listing_says_who_can_log_in() {
    let library = library();
    let conn = library.conn();
    add(&conn, "alex", "theirs", "user").expect("adds");

    let accounts = list(&conn).expect("lists");
    assert_eq!(accounts.len(), 2);
    assert_eq!(accounts[0].0.name, "local");
    assert!(!accounts[0].1, "the seeded row is still locked");
    assert_eq!(accounts[1].0.name, "alex");
    assert!(accounts[1].1);
}

/// The scoping is in the statement, so another account's key id revokes
/// nothing rather than depending on a caller having checked first.
#[test]
fn a_key_belongs_to_its_own_account_and_no_other() {
    let library = claimed_library();
    let conn = library.conn();
    let bob = add(&conn, "bob", "theirs", "user").expect("adds bob");
    let bobs = create_key(&conn, bob, "bobs-phone").expect("creates");
    let id: i64 = conn
        .query_row("SELECT id FROM api_key", [], |row| row.get(0))
        .expect("reads");

    assert!(
        !revoke_key(&conn, 1, id).expect("does not error"),
        "account 1 revoked account 2's key"
    );
    assert!(by_api_key(&conn, &bobs).expect("reads").is_some());
    assert!(revoke_key(&conn, bob, id).expect("revokes"));
    assert!(by_api_key(&conn, &bobs).expect("reads").is_none());
}

/// A lapsed window is swept; a live one is left, or the sweep would be a way to
/// clear a lockout by waiting for a restart.
#[test]
fn lapsed_attempt_windows_are_swept_and_live_ones_are_not() {
    let library = library();
    let conn = library.conn();
    conn.execute(
        "INSERT INTO login_attempt (key, window_start, count)
         VALUES ('old', datetime('now', '-1 day'), 3)",
        [],
    )
    .expect("a lapsed window");
    let live = attempt_key("203.0.113.9", "alice");
    note_failure(&conn, &live).expect("a live one");

    let swept = sweep_lapsed_attempts(&conn).expect("sweeps");
    assert_eq!(swept, 1);

    let left: i64 = conn
        .query_row("SELECT COUNT(*) FROM login_attempt", [], |row| row.get(0))
        .expect("counts");
    assert_eq!(left, 1, "the live window was swept with the lapsed one");
}

/// A key minted against an account nobody has claimed authenticates as nobody.
#[test]
fn a_key_on_a_locked_account_authenticates_as_nobody() {
    let library = library();
    let conn = library.conn();
    let secret = create_key(&conn, 1, "minted-too-early").expect("creates");

    assert!(
        by_api_key(&conn, &secret).expect("reads").is_none(),
        "a key authenticated an account that has never had a password"
    );

    // Once the account is claimed, the same key works — the refusal is about
    // the account's state, not about the key.
    let phc = credential::hash_password("now claimed").expect("hashes");
    conn.execute("UPDATE user SET password_hash = ?1 WHERE id = 1", [&phc])
        .expect("claims");
    assert!(by_api_key(&conn, &secret).expect("reads").is_some());
}

/// **The session lifecycle, asserted against the functions that do the work
/// rather than through `session_owner`.**
///
/// `session_owner` answers `None` for a session that was never opened just as
/// readily as for one that was properly closed.
#[test]
fn closing_a_session_deletes_the_row_rather_than_returning_ok() {
    let library = claimed_library();
    let conn = library.conn();
    let mine = credential::mint_token();
    let other = credential::mint_token();
    open_session(&conn, 1, &mine, None, None).expect("opens");
    open_session(&conn, 1, &other, None, None).expect("opens");

    close_session(&conn, &mine).expect("closes");

    assert_eq!(
        rows(&conn),
        1,
        "the row is still there, so `close_session` returned Ok without deleting"
    );
    assert!(session_owner(&conn, &mine).expect("reads").is_none());
    assert!(
        session_owner(&conn, &other).expect("reads").is_some(),
        "closing one session ended another"
    );

    // Closing a token nobody holds is not an error — logout must be idempotent,
    // since a browser can send it twice — but it must also not delete anything.
    close_session(&conn, "not a token").expect("no error");
    assert_eq!(rows(&conn), 1);
}

/// How many sessions exist, for the tests above and below. Read directly rather
/// than through `sessions_of`, so a defect in that function cannot make a test
/// of a different one pass.
fn rows(conn: &rusqlite::Connection) -> i64 {
    conn.query_row("SELECT COUNT(*) FROM session", [], |row| row.get(0))
        .expect("counts")
}

/// The sweep deletes what has lapsed and **counts what it deleted**, so the
/// number is asserted against a known population.
#[test]
fn the_sweep_takes_the_expired_sessions_and_counts_them() {
    let library = claimed_library();
    let conn = library.conn();
    let live = credential::mint_token();
    open_session(&conn, 1, &live, None, None).expect("opens");

    // Two lapsed and one live, so neither `Ok(0)` nor `Ok(1)` can pass: the
    // count, the survivors and the casualties are three different numbers.
    for token in [credential::mint_token(), credential::mint_token()] {
        conn.execute(
            "INSERT INTO session (token_sha256, user_id, expires)
             VALUES (?1, 1, datetime('now', '-1 day'))",
            rusqlite::params![credential::token_sha256(&token)],
        )
        .expect("a lapsed session");
    }
    assert_eq!(rows(&conn), 3);

    let swept = sweep_expired_sessions(&conn).expect("sweeps");
    assert_eq!(swept, 2, "the count is not what was deleted");
    assert_eq!(rows(&conn), 1, "the sweep did not delete what it counted");
    assert!(
        session_owner(&conn, &live).expect("reads").is_some(),
        "the sweep took a session that had not expired"
    );

    assert_eq!(
        sweep_expired_sessions(&conn).expect("sweeps"),
        0,
        "a second sweep found something to delete"
    );
}

/// Only a session that has expired is one for the lazy sweep: not a live one,
/// and not a token that names no session, which is what an invented cookie is.
#[test]
fn only_an_expired_session_has_expired() {
    let library = claimed_library();
    let conn = library.conn();
    let live = credential::mint_token();
    open_session(&conn, 1, &live, None, None).expect("opens");
    let expired = credential::mint_token();
    conn.execute(
        "INSERT INTO session (token_sha256, user_id, expires)
         VALUES (?1, 1, datetime('now', '-1 day'))",
        rusqlite::params![credential::token_sha256(&expired)],
    )
    .expect("a lapsed session");

    let has_expired = |token: &str| session_has_expired(&conn, token).expect("reads");
    assert_eq!(
        (
            has_expired(&expired),
            has_expired(&live),
            has_expired(&credential::mint_token())
        ),
        (true, false, false),
        "(an expired session, a live one, a token naming none)"
    );
}

/// `sessions_of` must list the sessions rather than nothing, and its `current`
/// flag must not be inverted. Both need a fixture where the right answer and
/// the wrong one are different shapes.
#[test]
fn listing_sessions_names_them_and_marks_the_one_asking() {
    let library = claimed_library();
    let conn = library.conn();
    let mine = credential::mint_token();
    let theirs = credential::mint_token();
    open_session(&conn, 1, &mine, Some("this browser"), Some("203.0.113.9")).expect("opens");
    open_session(&conn, 1, &theirs, Some("the tablet"), None).expect("opens");

    // A second account's session, to prove the query is scoped: `Ok(vec![])`
    // is not the only wrong answer, and neither is "everything".
    add(&conn, "someone-else", "theirs", "user").expect("adds");
    let stranger = credential::mint_token();
    let other_id = id_of(&conn, "someone-else")
        .expect("reads")
        .expect("exists");
    open_session(&conn, other_id, &stranger, None, None).expect("opens");

    let listed = sessions_of(&conn, 1, Some(&mine)).expect("lists");
    assert_eq!(listed.len(), 2, "listed the wrong number of sessions");
    assert!(
        listed
            .iter()
            .all(|s| s.id != credential::token_sha256(&stranger)),
        "another account's session appeared in this account's list"
    );

    let current: Vec<&SessionSummary> = listed.iter().filter(|s| s.current).collect();
    assert_eq!(
        current.len(),
        1,
        "exactly one row is the browser doing the asking, and inverting the \
         comparison marks the other one instead"
    );
    assert_eq!(current[0].id, credential::token_sha256(&mine));
    assert_eq!(current[0].user_agent.as_deref(), Some("this browser"));
    assert_eq!(current[0].ip.as_deref(), Some("203.0.113.9"));

    // No token offered means no row is current — not that the first one is.
    let anonymous = sessions_of(&conn, 1, None).expect("lists");
    assert!(
        anonymous.iter().all(|s| !s.current),
        "a listing with no token in hand marked a row as the current browser"
    );
}

/// `revoke_session` answers whether it ended a session. Its answer is what the
/// route turns into 404 or 204, so a constant is a route that lies in one
/// direction or the other.
#[test]
fn revoking_a_session_ends_that_one_and_says_whether_it_did() {
    let library = claimed_library();
    let conn = library.conn();
    let mine = credential::mint_token();
    let theirs = credential::mint_token();
    open_session(&conn, 1, &mine, None, None).expect("opens");
    open_session(&conn, 1, &theirs, None, None).expect("opens");

    let id = credential::token_sha256(&theirs);
    assert!(
        revoke_session(&conn, 1, &id).expect("revokes"),
        "answered false for a session it was asked to end"
    );
    assert!(session_owner(&conn, &theirs).expect("reads").is_none());
    assert!(
        session_owner(&conn, &mine).expect("reads").is_some(),
        "revoking one session ended another"
    );

    // Twice is false the second time — `rows > 0` against `>=`, which would
    // answer true for the zero rows a second revoke deletes.
    assert!(
        !revoke_session(&conn, 1, &id).expect("revokes"),
        "answered true for a session that was already gone"
    );

    // **Scoped to the account.** An id from one account's listing must not end
    // another account's session, and the answer must be false rather than an
    // error — the route turns it into a 404, which is what makes another
    // account's session id indistinguishable from one that never existed.
    add(&conn, "someone-else", "theirs", "user").expect("adds");
    let other_id = id_of(&conn, "someone-else")
        .expect("reads")
        .expect("exists");
    assert!(
        !revoke_session(&conn, other_id, &credential::token_sha256(&mine)).expect("revokes"),
        "one account revoked another account's session"
    );
    assert!(
        session_owner(&conn, &mine).expect("reads").is_some(),
        "and it actually deleted it"
    );
}

fn a_root(conn: &rusqlite::Connection, id: i64, path: &str) {
    crate::test_support::plant_root(conn, id, path);
}

/// The library root `root` is filed under.
fn library_of(conn: &rusqlite::Connection, root: i64) -> i64 {
    crate::test_support::library_of_root(conn, root)
}

#[test]
fn granting_a_library_is_idempotent_and_says_which_it_was() {
    let library = library();
    let conn = library.conn();
    a_root(&conn, 7, "/library");

    assert!(
        grant_library(&conn, 1, library_of(&conn, 7)).expect("grants"),
        "the first grant is new"
    );
    assert!(
        !grant_library(&conn, 1, library_of(&conn, 7)).expect("grants again"),
        "granting twice is not an error and is not a second grant"
    );
    assert_eq!(
        access_for(&conn, 1).expect("reads"),
        Access::Only {
            roots: vec![7],
            libraries: vec![library_of(&conn, 7)],
        }
    );
}

#[test]
fn revoking_a_library_says_whether_there_was_one() {
    let library = library();
    let conn = library.conn();
    a_root(&conn, 7, "/library");
    grant_library(&conn, 1, library_of(&conn, 7)).expect("grants");

    assert!(
        revoke_library(&conn, 1, library_of(&conn, 7)).expect("revokes"),
        "the grant was there"
    );
    assert!(
        !revoke_library(&conn, 1, library_of(&conn, 7)).expect("revokes again"),
        "revoking what is not granted is not an error"
    );
    assert_eq!(
        access_for(&conn, 1).expect("reads"),
        Access::roots(Vec::new()),
        "revoking the last grant leaves the account seeing no library, not every library"
    );
}

/// A new account sees every library until an administrator limits it.
/// Pinned here rather than only at the route, because migration 17's
/// backfill leaves each account without a grant at that default.
#[test]
fn an_account_with_no_grant_sees_every_library() {
    let library = library();
    let conn = library.conn();
    assert_eq!(access_for(&conn, 1).expect("reads"), Access::Every);
}

/// Ids that differ between libraries and roots, so a join on the wrong pair
/// cannot pass by coincidence.
fn a_two_dir_library_and_another(conn: &rusqlite::Connection) {
    conn.execute_batch(
        "INSERT INTO library (id, name) VALUES (70, 'Shelf'), (80, 'Other');
         INSERT INTO root (id, path) VALUES (7, '/srv/manga'), (8, '/srv/raw'), (9, '/srv/other');
         INSERT INTO library_root (library_id, root_id) VALUES (70, 7), (70, 8), (80, 9);",
    )
    .expect("a library of two directories and one of one");
}

#[test]
fn a_granted_library_resolves_to_every_one_of_its_dirs() {
    let library = claimed_library();
    let conn = library.conn();
    a_two_dir_library_and_another(&conn);
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");

    assert!(grant_library(&conn, id, 70).expect("grants"), "a new grant");
    assert!(
        !grant_library(&conn, id, 70).expect("grants again"),
        "and not a second one"
    );

    assert_eq!(
        access_for(&conn, id).expect("reads"),
        Access::Only {
            roots: vec![7, 8],
            libraries: vec![70],
        },
        "both directories, not Other's"
    );
    assert_eq!(libraries_for(&conn, id).expect("reads"), vec![70]);
    assert_eq!(
        granted_libraries(&conn, id).expect("reads"),
        vec![(70, "Shelf".to_string())]
    );
}

/// **Granting a library to an account that sees every library narrows it** to
/// that library, since a grant is "only these". A new account starts at every
/// library.
#[test]
fn granting_a_library_to_an_account_seeing_every_library_narrows_it_to_that_one() {
    let library = claimed_library();
    let conn = library.conn();
    a_two_dir_library_and_another(&conn);
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");
    assert_eq!(access_for(&conn, id).expect("reads"), Access::Every);

    assert!(grant_library(&conn, id, 80).expect("grants Other"));

    assert_eq!(
        access_for(&conn, id).expect("reads"),
        Access::Only {
            roots: vec![9],
            libraries: vec![80],
        },
        "Other's one directory, and nothing of Shelf"
    );
}

/// **A second library granted to an account already limited is a change**,
/// though the limit itself does not move: only the row is new, and the answer
/// has to count it alone, or the CLI says "nothing to do" over a grant it
/// wrote.
#[test]
fn granting_another_library_to_a_limited_account_is_new_and_repeating_it_is_not() {
    let library = claimed_library();
    let conn = library.conn();
    a_two_dir_library_and_another(&conn);
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");
    assert!(grant_library(&conn, id, 70).expect("grants Shelf"));
    assert_eq!(
        access_for(&conn, id).expect("reads"),
        Access::Only {
            roots: vec![7, 8],
            libraries: vec![70],
        }
    );

    assert!(
        grant_library(&conn, id, 80).expect("grants Other"),
        "a different library is a new grant on an account already limited"
    );
    assert!(
        !grant_library(&conn, id, 80).expect("grants Other again"),
        "the same library again is not"
    );
    assert_eq!(
        access_for(&conn, id).expect("reads"),
        Access::Only {
            roots: vec![7, 8, 9],
            libraries: vec![70, 80],
        },
        "both libraries' directories"
    );
}

/// `set_every_library` lifts the limit: the rows go, the account sees every
/// library, and the answer says whether anything changed. An account granted
/// nothing holds no row to delete and still changes.
#[test]
fn setting_every_library_lifts_the_limit_and_says_whether_it_changed_anything() {
    let library = claimed_library();
    let conn = library.conn();
    a_two_dir_library_and_another(&conn);
    let granted = add(&conn, "reader", "pw", "user").expect("adds an account");
    grant_library(&conn, granted, 70).expect("grants Shelf");
    let blind = add(&conn, "blind", "pw", "user").expect("adds another");
    grant_library(&conn, blind, 80).expect("grants Other");
    revoke_library(&conn, blind, 80).expect("and takes it back");
    assert_eq!(
        access_for(&conn, blind).expect("reads"),
        Access::roots(Vec::new())
    );

    for id in [granted, blind] {
        assert!(
            set_every_library(&conn, id).expect("lifts"),
            "account {id}: changed"
        );
        assert_eq!(
            access_for(&conn, id).expect("reads"),
            Access::Every,
            "account {id}"
        );
        assert!(
            libraries_for(&conn, id).expect("reads").is_empty(),
            "account {id}: its rows went"
        );
        assert!(
            !set_every_library(&conn, id).expect("lifts again"),
            "account {id}: nothing left to change"
        );
    }
}

/// [`a_two_dir_library_and_another`], a library `Zines` whose name and
/// directory's path sort after `Other`'s though its ids sort before, and two
/// accounts: `reader` granted `Other` and `Zines`, `other` granted `Shelf`
/// and `Other`. Answers the two accounts in that order.
fn two_accounts_granted_libraries(conn: &rusqlite::Connection) -> (i64, i64) {
    a_two_dir_library_and_another(conn);
    conn.execute_batch(
        "INSERT INTO library (id, name) VALUES (60, 'Zines');
         INSERT INTO root (id, path) VALUES (6, '/srv/zines');
         INSERT INTO library_root (library_id, root_id) VALUES (60, 6);",
    )
    .expect("a library of one directory");
    let reader = add(conn, "reader", "pw", "user").expect("adds an account");
    let other = add(conn, "other", "pw", "user").expect("adds another");
    grant_library(conn, reader, 80).expect("grants Other");
    grant_library(conn, reader, 60).expect("grants Zines");
    grant_library(conn, other, 70).expect("grants the other account Shelf");
    grant_library(conn, other, 80).expect("and Other");
    (reader, other)
}

/// The directories a grant resolves to are those of the account's own libraries,
/// by id for the guard.
#[test]
fn granted_dirs_are_read_per_account_and_in_order() {
    let library = claimed_library();
    let conn = library.conn();
    let (reader, _other) = two_accounts_granted_libraries(&conn);

    assert_eq!(
        access_for(&conn, reader).expect("reads"),
        Access::Only {
            roots: vec![6, 9],
            libraries: vec![60, 80],
        },
        "ascending by id, and not the other account's"
    );
}

/// Each account's grants are its own, and a listing is in its stated order.
#[test]
fn granted_libraries_are_read_per_account_and_in_order() {
    let library = claimed_library();
    let conn = library.conn();
    let (reader, other) = two_accounts_granted_libraries(&conn);

    assert_eq!(
        libraries_for(&conn, reader).expect("reads"),
        vec![60, 80],
        "ascending by id, and not the other account's"
    );
    assert_eq!(
        granted_libraries(&conn, reader).expect("reads"),
        vec![(80, "Other".to_string()), (60, "Zines".to_string())],
        "by name, and not the other account's"
    );

    assert!(
        revoke_library(&conn, reader, 80).expect("revokes"),
        "the grant was there"
    );
    assert_eq!(
        libraries_for(&conn, reader).expect("reads"),
        vec![60],
        "the library named went, and only that one"
    );
    assert_eq!(
        libraries_for(&conn, other).expect("reads"),
        vec![70, 80],
        "and no other account's grant of it"
    );
}

/// A library id no row holds is refused.
#[test]
fn granting_a_library_that_does_not_exist_is_an_error() {
    let library = claimed_library();
    let conn = library.conn();
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");

    let why = grant_library(&conn, id, 999).expect_err("there is no library 999");

    assert!(why.contains("999"), "{why}");
    assert!(libraries_for(&conn, id).expect("reads").is_empty());
}

/// A list names libraries. `7` is a directory of library 70 and no library's id,
/// so a writer that read the list as directories would grant 70 for it.
#[test]
fn a_libraries_list_names_libraries_and_never_a_dir() {
    let library = claimed_library();
    let conn = library.conn();
    a_two_dir_library_and_another(&conn);
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");

    update(
        &conn,
        id,
        &Patch {
            grant: Some(Grant::Libraries(vec![70])),
            ..Patch::default()
        },
        None,
    )
    .expect("updates");
    assert_eq!(libraries_for(&conn, id).expect("reads"), vec![70]);
    assert_eq!(
        access_for(&conn, id).expect("reads"),
        Access::Only {
            roots: vec![7, 8],
            libraries: vec![70],
        },
        "the library, with both its directories"
    );

    let why = update(
        &conn,
        id,
        &Patch {
            grant: Some(Grant::Libraries(vec![7])),
            ..Patch::default()
        },
        None,
    )
    .expect_err("there is no library 7");
    assert!(
        matches!(&why, WriteError::Unusable(text) if text.contains("there is no library 7")),
        "{why:?}"
    );
    assert_eq!(
        libraries_for(&conn, id).expect("reads"),
        vec![70],
        "the refusal wrote nothing"
    );

    update(
        &conn,
        id,
        &Patch {
            grant: Some(Grant::Libraries(vec![80])),
            ..Patch::default()
        },
        None,
    )
    .expect("updates");
    assert_eq!(
        libraries_for(&conn, id).expect("reads"),
        vec![80],
        "replaced, not appended"
    );
}

/// A list refused part-way writes nothing, and nothing else the same patch
/// carried: the first id is a library, the second is not. The grants are
/// untouched, and the name and capability written before the grants were
/// reached are undone with them, because the patch is one transaction.
#[test]
fn a_libraries_list_refused_part_way_writes_nothing_of_the_patch() {
    let library = claimed_library();
    let conn = library.conn();
    a_two_dir_library_and_another(&conn);
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");
    grant_library(&conn, id, 80).expect("grants Other");

    let why = update(
        &conn,
        id,
        &Patch {
            name: Some("renamed".to_string()),
            can_stream: Some(false),
            grant: Some(Grant::Libraries(vec![70, 999])),
            ..Patch::default()
        },
        None,
    )
    .expect_err("there is no library 999");

    assert!(
        matches!(&why, WriteError::Unusable(text) if text.contains("there is no library 999")),
        "{why:?}"
    );
    assert_eq!(
        libraries_for(&conn, id).expect("reads"),
        vec![80],
        "neither the good id was granted nor the held one revoked"
    );
    let account = by_id(&conn, id).expect("reads").expect("the account");
    assert_eq!(account.name, "reader", "the rename was undone");
    assert!(account.can_stream, "and so was the capability");
}

/// A list naming one library twice is accepted rather than refused as a
/// mistake, and the account holds the library once, as the table's key
/// requires.
#[test]
fn a_libraries_list_naming_one_library_twice_grants_it_once() {
    let library = claimed_library();
    let conn = library.conn();
    a_two_dir_library_and_another(&conn);
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");

    update(
        &conn,
        id,
        &Patch {
            grant: Some(Grant::Libraries(vec![70, 70])),
            ..Patch::default()
        },
        None,
    )
    .expect("updates");

    assert_eq!(libraries_for(&conn, id).expect("reads"), vec![70]);
}

// --- spec C4 §4: user administration -------------------------------------

#[test]
fn a_patch_writes_the_columns_it_names_and_leaves_the_others() {
    let library = claimed_library();
    let conn = library.conn();
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");

    let patch = Patch {
        can_download: Some(false),
        ..Patch::default()
    };
    let after = update(&conn, id, &patch, None).expect("updates");

    assert!(!after.can_download, "the named column changed");
    assert!(after.can_stream, "an unnamed column is left alone");
    assert_eq!(after.name, "reader", "an unnamed column is left alone");
    assert_eq!(after.role, "user", "an unnamed column is left alone");
}

/// PR2 §2's invariant 1, by the demotion route rather than the delete one.
/// `promote` already refuses the same lockout from the other end.
#[test]
fn demoting_the_only_administrator_who_can_log_in_is_refused() {
    let library = claimed_library();
    let conn = library.conn();

    let patch = Patch {
        role: Some("user".to_string()),
        ..Patch::default()
    };
    let why = update(&conn, 1, &patch, None).expect_err("refuses");

    assert!(matches!(why, WriteError::Refused(_)), "{why:?}");
    assert!(
        why.to_string().contains("no administrator"),
        "the message says what would be left: {why}"
    );
    assert_eq!(
        by_id(&conn, 1).expect("reads").expect("exists").role,
        "admin",
        "the refusal wrote nothing"
    );
}

/// PR2 §2's rule 2, and it is deliberately tested **with a second admin
/// present** so it cannot pass by accidentally re-testing invariant 1: the
/// library keeps an administrator either way, and the refusal is about who is
/// asking.
#[test]
fn an_administrator_cannot_demote_themselves_even_beside_another_one() {
    let library = claimed_library();
    let conn = library.conn();
    let second = add(&conn, "second", "pw", "admin").expect("adds a second admin");
    let patch = Patch {
        role: Some("user".to_string()),
        ..Patch::default()
    };

    let why = update(&conn, second, &patch, Some(second)).expect_err("refuses");
    assert!(matches!(why, WriteError::Refused(_)), "{why:?}");
    assert!(
        why.to_string().contains("another administrator"),
        "the message names the way out: {why}"
    );

    let done = update(&conn, second, &patch, Some(1)).expect("a different admin may");
    assert_eq!(done.role, "user");
}

/// The CLI has no session to be, so it passes `None` and rule 2 does not fire
/// for it — invariant 1 still does, which the test above this one covers.
#[test]
fn an_actorless_caller_may_demote_an_administrator_beside_another_one() {
    let library = claimed_library();
    let conn = library.conn();
    let second = add(&conn, "second", "pw", "admin").expect("adds a second admin");

    let done = update(
        &conn,
        second,
        &Patch {
            role: Some("user".to_string()),
            ..Patch::default()
        },
        None,
    )
    .expect("no actor, no self-demotion rule");
    assert_eq!(done.role, "user");
}

/// `004_auth.sql` gives `role` a `CHECK (role IN ('admin', 'user'))`, so a role
/// that is neither cannot be stored and quietly read as a reader by
/// `Principal::from_account`'s `== "admin"`. `update` lets the constraint
/// refuse rather than keeping a second list of the two words.
#[test]
fn a_role_that_is_neither_word_is_refused_and_writes_nothing() {
    let library = claimed_library();
    let conn = library.conn();
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");

    let why = update(
        &conn,
        id,
        &Patch {
            role: Some("moderator".to_string()),
            ..Patch::default()
        },
        None,
    )
    .expect_err("refuses");

    assert!(
        matches!(why, WriteError::Unusable(_)),
        "a role the schema refuses is the caller's mistake, not a conflict \
         and not a fault: {why:?}"
    );
    assert!(
        why.to_string().contains("moderator"),
        "the message names the value: {why}"
    );
    assert_eq!(
        by_id(&conn, id).expect("reads").expect("exists").role,
        "user",
        "the refusal wrote nothing"
    );
}

/// An id naming no account is an error rather than a silent no-op: every
/// caller of this function is about to render what it returns.
#[test]
fn patching_an_account_that_does_not_exist_names_the_id() {
    let library = claimed_library();
    let conn = library.conn();

    let why = update(&conn, 4242, &Patch::default(), None).expect_err("refuses");
    assert!(why.to_string().contains("4242"), "{why}");
}

/// Two directories, each a library of its own, to grant: a test about *replacing* a
/// grant list needs more
/// than one id to tell "replaced" from "appended".
fn two_roots(conn: &rusqlite::Connection) -> (i64, i64) {
    a_root(conn, 7, "/srv/manga");
    a_root(conn, 8, "/srv/raw");
    (7, 8)
}

/// PR2 §1.2: a `libraries` list replaces the grant set wholesale rather than
/// adding to it.
#[test]
fn a_libraries_list_replaces_the_grants_rather_than_adding_to_them() {
    let library = claimed_library();
    let conn = library.conn();
    let (first, second) = two_roots(&conn);
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");
    grant_library(&conn, id, library_of(&conn, first)).expect("grants the first");

    update(
        &conn,
        id,
        &Patch {
            grant: Some(Grant::Libraries(vec![library_of(&conn, second)])),
            ..Patch::default()
        },
        None,
    )
    .expect("updates");

    assert_eq!(
        access_for(&conn, id).expect("reads"),
        Access::Only {
            roots: vec![second],
            libraries: vec![library_of(&conn, second)],
        },
        "the list replaced the grants; it did not append to them"
    );
}

/// A list naming two libraries grants both, and a list leaving two
/// held libraries out revokes both. The other account's grants do not move.
#[test]
fn a_libraries_list_across_several_libraries_revokes_and_grants_each() {
    let library = claimed_library();
    let conn = library.conn();
    let (reader, other) = two_accounts_granted_libraries(&conn);

    update(
        &conn,
        reader,
        &Patch {
            grant: Some(Grant::Libraries(vec![70])),
            ..Patch::default()
        },
        None,
    )
    .expect("updates");
    assert_eq!(
        libraries_for(&conn, reader).expect("reads"),
        vec![70],
        "both libraries the list left out went"
    );

    update(
        &conn,
        reader,
        &Patch {
            grant: Some(Grant::Libraries(vec![60, 80])),
            ..Patch::default()
        },
        None,
    )
    .expect("updates");
    assert_eq!(
        libraries_for(&conn, reader).expect("reads"),
        vec![60, 80],
        "each library the list named was granted"
    );

    update(
        &conn,
        reader,
        &Patch {
            grant: Some(Grant::Libraries(vec![70, 80])),
            ..Patch::default()
        },
        None,
    )
    .expect("updates");
    assert_eq!(
        libraries_for(&conn, reader).expect("reads"),
        vec![70, 80],
        "one library held and wanted stays, one is added, and the one left out goes"
    );
    assert_eq!(
        libraries_for(&conn, other).expect("reads"),
        vec![70, 80],
        "and the other account's grants are where they were"
    );
}

/// An absent `grant` leaves the grants alone, which is the difference between
/// `None` and `Some(Grant::Libraries(vec![]))`, no library.
#[test]
fn a_patch_without_a_libraries_key_leaves_the_grants_alone() {
    let library = claimed_library();
    let conn = library.conn();
    let (first, _second) = two_roots(&conn);
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");
    grant_library(&conn, id, library_of(&conn, first)).expect("grants the first");

    update(
        &conn,
        id,
        &Patch {
            can_stream: Some(false),
            ..Patch::default()
        },
        None,
    )
    .expect("updates");

    assert_eq!(
        access_for(&conn, id).expect("reads"),
        Access::Only {
            roots: vec![first],
            libraries: vec![library_of(&conn, first)],
        }
    );
}

/// **An empty list is no library, never every library** (O220): emptying a
/// grant must not widen it. Asked of an account holding a grant and of one
/// that saw every library.
#[test]
fn an_empty_libraries_list_leaves_an_account_seeing_no_library() {
    let library = claimed_library();
    let conn = library.conn();
    let (first, _second) = two_roots(&conn);
    let granted = add(&conn, "reader", "pw", "user").expect("adds an account");
    grant_library(&conn, granted, library_of(&conn, first)).expect("grants the first");
    let open = add(&conn, "open", "pw", "user").expect("adds an account seeing every library");

    for id in [granted, open] {
        update(
            &conn,
            id,
            &Patch {
                grant: Some(Grant::Libraries(Vec::new())),
                ..Patch::default()
            },
            None,
        )
        .expect("updates");

        assert_eq!(
            access_for(&conn, id).expect("reads"),
            Access::roots(Vec::new()),
            "account {id} sees no library"
        );
    }
}

/// `Grant::Every` deletes the account's rows and leaves it seeing every
/// library, so a later "only these" starts from nothing rather than from rows
/// left waiting.
#[test]
fn granting_every_library_deletes_the_grants_and_sees_every_library() {
    let library = claimed_library();
    let conn = library.conn();
    let (reader, other) = two_accounts_granted_libraries(&conn);

    update(
        &conn,
        reader,
        &Patch {
            grant: Some(Grant::Every),
            ..Patch::default()
        },
        None,
    )
    .expect("updates");

    assert_eq!(access_for(&conn, reader).expect("reads"), Access::Every);
    assert!(
        libraries_for(&conn, reader).expect("reads").is_empty(),
        "its rows went"
    );
    assert_eq!(
        libraries_for(&conn, other).expect("reads"),
        vec![70, 80],
        "and the other account's are where they were"
    );
}

/// A refused role change must not leave a half-written grant list behind it —
/// both halves are inside one `Nested` scope.
#[test]
fn a_refused_role_change_writes_no_grants_either() {
    let library = claimed_library();
    let conn = library.conn();
    let (first, second) = two_roots(&conn);
    grant_library(&conn, 1, library_of(&conn, first)).expect("grants the admin the first library");

    update(
        &conn,
        1,
        &Patch {
            role: Some("user".to_string()),
            grant: Some(Grant::Libraries(vec![library_of(&conn, second)])),
            ..Patch::default()
        },
        None,
    )
    .expect_err("the only administrator cannot be demoted");

    assert_eq!(
        access_for(&conn, 1).expect("reads"),
        Access::Only {
            roots: vec![first],
            libraries: vec![library_of(&conn, first)],
        },
        "the refusal happened before anything was written"
    );
}

/// C4 §4's counts, taken before anything is deleted. Deliberately over an
/// account carrying one of everything, so a `Removal` that reported zeros for
/// four of the five fields could not pass.
#[test]
fn removing_an_account_states_what_it_costs_before_it_acts() {
    let library = claimed_library();
    let conn = library.conn();
    let (first, _second) = two_roots(&conn);
    let work = a_work(&conn);
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");
    grant_library(&conn, id, library_of(&conn, first)).expect("grants a root");
    create_key(&conn, id, "tablet").expect("mints a key");
    open_session(&conn, id, "tok", None, None).expect("opens a session");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (?1, ?2, 'raw', 3)",
        rusqlite::params![id, work],
    )
    .expect("records a position");
    conn.execute(
        "INSERT INTO note (id, user_id, work_id, edition, slot, body, created, updated)
         VALUES ('n1', ?1, ?2, 'raw', 3, 'hi', '2026-01-01', '2026-01-01')",
        rusqlite::params![id, work],
    )
    .expect("records a note");

    let quoted = removal_cost(&conn, id).expect("costs it");
    assert_eq!(
        quoted,
        Removal {
            name: "reader".to_string(),
            positions: 1,
            notes: 1,
            sessions: 1,
            keys: 1,
            grants: 1,
        }
    );
    assert!(
        by_id(&conn, id).expect("reads").is_some(),
        "a quote deletes nothing"
    );

    let done = remove(&conn, id).expect("removes");
    assert_eq!(
        done, quoted,
        "the removal answers the counts from before it"
    );
    assert!(by_id(&conn, id).expect("reads").is_none());
}

/// Five tables cascade from `user(id)`, and they only cascade because
/// `PRAGMA foreign_keys` is ON per connection (`Library::configure`). A test
/// that opened a bare `rusqlite::Connection` would see no cascade at all and
/// would pass a wrong answer as right — so this asserts the rows are gone, not
/// just that the account is.
#[test]
fn removing_an_account_takes_its_positions_notes_sessions_keys_and_grants() {
    let library = claimed_library();
    let conn = library.conn();
    let (first, _second) = two_roots(&conn);
    let work = a_work(&conn);
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");
    grant_library(&conn, id, library_of(&conn, first)).expect("grants a root");
    create_key(&conn, id, "tablet").expect("mints a key");
    open_session(&conn, id, "tok", None, None).expect("opens a session");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (?1, ?2, 'raw', 3)",
        rusqlite::params![id, work],
    )
    .expect("records a position");

    remove(&conn, id).expect("removes");

    for table in ["progress", "session", "api_key", "user_library"] {
        let left: i64 = conn
            .query_row(
                &format!("SELECT COUNT(*) FROM {table} WHERE user_id = ?1"),
                [id],
                |r| r.get(0),
            )
            .expect("counts");
        assert_eq!(left, 0, "`{table}` kept a row for a deleted account");
    }
    let works: i64 = conn
        .query_row("SELECT COUNT(*) FROM work", [], |r| r.get(0))
        .expect("counts");
    assert_eq!(works, 1, "deleting a person deletes none of the library");
}

/// PR2 §2's invariant 1, by the delete route.
#[test]
fn the_last_administrator_who_can_log_in_cannot_be_deleted() {
    let library = claimed_library();
    let conn = library.conn();
    add(&conn, "reader", "pw", "user").expect("adds a reader, who is not an admin");

    let why = remove(&conn, 1).expect_err("refuses");
    assert!(matches!(why, WriteError::Refused(_)), "{why:?}");
    assert!(
        why.to_string().contains("no administrator"),
        "the message says what would be left: {why}"
    );
    assert!(by_id(&conn, 1).expect("reads").is_some());
}

/// The same invariant, satisfied: a second administrator makes the first
/// removable.
#[test]
fn an_administrator_beside_another_one_can_be_deleted() {
    let library = claimed_library();
    let conn = library.conn();
    let second = add(&conn, "second", "pw", "admin").expect("adds a second admin");

    remove(&conn, second).expect("removes");
    assert!(by_id(&conn, second).expect("reads").is_none());
}

/// An id naming no account is an error, not a silent success reporting zeros.
#[test]
fn removing_an_account_that_does_not_exist_names_the_id() {
    let library = claimed_library();
    let conn = library.conn();
    assert!(
        removal_cost(&conn, 4242)
            .expect_err("refuses")
            .to_string()
            .contains("4242")
    );
    assert!(
        remove(&conn, 4242)
            .expect_err("refuses")
            .to_string()
            .contains("4242")
    );
}

/// **The quote runs the same refusal the commit runs.** `removal_cost` must not
/// answer counts for a deletion `remove` would then refuse, or an operator
/// would read the counts, confirm, and meet the refusal afterwards — on the
/// route whose whole purpose is to say what will happen.
#[test]
fn quoting_the_removal_of_the_last_administrator_is_refused_like_the_removal() {
    let library = claimed_library();
    let conn = library.conn();
    add(&conn, "reader", "pw", "user").expect("adds a reader");

    let quoted = removal_cost(&conn, 1).expect_err("the quote refuses");
    let done = remove(&conn, 1).expect_err("and so does the removal");
    assert_eq!(quoted, done, "one refusal, stated identically by both");
}

/// **A patch's password lands in the same transaction as its columns**, so a
/// store fault on the password cannot leave the role and capability changes
/// committed beside a failed request. Asserted here through the one failure
/// that is reachable without breaking the disk.
#[test]
fn a_patch_with_a_refused_password_writes_none_of_its_columns() {
    let library = claimed_library();
    let conn = library.conn();
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");

    let why = update(
        &conn,
        id,
        &Patch {
            can_stream: Some(false),
            password: Some(String::new()),
            ..Patch::default()
        },
        None,
    )
    .expect_err("refuses");
    assert!(matches!(why, WriteError::Unusable(_)), "{why:?}");

    let after = by_id(&conn, id).expect("reads").expect("exists");
    assert!(
        after.can_stream,
        "the column change went in with the refused password and must not have landed"
    );
}

/// The password half of a patch ends every session and keeps every key, as
/// `set_password(.., None)` does.
#[test]
fn a_patched_password_ends_every_session_and_keeps_every_key() {
    let library = claimed_library();
    let conn = library.conn();
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");
    open_session(&conn, id, "tok", None, None).expect("opens a session");
    create_key(&conn, id, "tablet").expect("mints a key");

    update(
        &conn,
        id,
        &Patch {
            password: Some("rotated".to_string()),
            ..Patch::default()
        },
        None,
    )
    .expect("updates");

    assert!(sessions_of(&conn, id, None).expect("reads").is_empty());
    assert_eq!(keys_of(&conn, id).expect("reads").len(), 1);
    let (_, stored) = by_name(&conn, "reader").expect("reads").expect("exists");
    assert!(credential::verify_password_in(
        &mut credential::WorkingMemory::new(),
        "rotated",
        &stored
    ));
}

/// A patch that revokes the keys does it with the password or not at all: one
/// whose keys cannot be revoked leaves the old password and every session.
#[test]
fn a_patched_password_revokes_the_keys_it_is_asked_to_or_changes_nothing() {
    let library = claimed_library();
    let conn = library.conn();
    let id = add(&conn, "reader", "pw", "user").expect("adds an account");
    open_session(&conn, id, "tok", None, None).expect("opens a session");
    create_key(&conn, id, "tablet").expect("mints a key");
    create_key(&conn, 1, "another account's").expect("mints a key");
    let held = || {
        (
            by_name(&conn, "reader").expect("reads").expect("exists").1,
            sessions_of(&conn, id, None).expect("lists").len(),
            keys_of(&conn, id).expect("lists").len(),
        )
    };
    let before = held();
    let patch = Patch {
        password: Some("rotated".to_string()),
        revoke_keys: true,
        ..Patch::default()
    };
    conn.execute_batch(
        "CREATE TRIGGER a_key_fault BEFORE DELETE ON api_key
         BEGIN SELECT RAISE(ABORT, 'a planted store fault'); END;",
    )
    .expect("plants the fault");

    let why = update(&conn, id, &patch, None).expect_err("the delete is refused");
    assert!(
        matches!(&why, WriteError::Failed(why) if why.contains("a planted store fault")),
        "{why:?}"
    );
    assert_eq!(held(), before);

    conn.execute_batch("DROP TRIGGER a_key_fault")
        .expect("lifts the fault");
    update(&conn, id, &patch, None).expect("updates");
    let (hash, sessions, keys) = held();
    assert_ne!(hash, before.0);
    assert_eq!((sessions, keys), (0, 0));
    assert_eq!(keys_of(&conn, 1).expect("lists").len(), 1);
}

/// **An administrator may patch their own row while sending their role back
/// unchanged**, which is what a form that PATCHes every field does on every
/// save. Without `role != current.role` guarding it, the self-demotion refusal
/// would fire on an edit that changes no role at all.
///
/// Pinned because the mutation sweep cannot: `replace && with || in update`
/// is *unviable* — the `&&` sits in a let-chain and the mutant does not
/// compile — so the sweep reports the condition as unreachable rather than
/// as untested.
#[test]
fn an_administrator_may_edit_their_own_row_while_resending_their_role() {
    let library = claimed_library();
    let conn = library.conn();

    let after = update(
        &conn,
        1,
        &Patch {
            name: Some("renamed".to_string()),
            role: Some("admin".to_string()),
            ..Patch::default()
        },
        Some(1),
    )
    .expect("an unchanged role is not a demotion");

    assert_eq!(after.name, "renamed");
    assert_eq!(after.role, "admin");
}

/// **Every resolver reads the column, not just the one a patch test drives.**
///
/// This module holds five separate `SELECT` lists naming the capability
/// columns — `by_name`, `by_api_key`, `session_owner`, `by_id` and `list`.
/// [`account_from_row`] reads them by name, so adding a column to four of the
/// five is not a compile error anywhere: it is one resolver quietly reporting
/// `can_stamp = false` for an account that holds it, and which resolver
/// depends on how the caller authenticated. An OPDS client would stamp and a
/// browser would not, or the other way round.
#[test]
fn every_resolver_reports_can_stamp() {
    let library = claimed_library();
    let conn = library.conn();
    conn.execute("UPDATE user SET can_stamp = 1 WHERE id = 1", [])
        .expect("granting the capability");
    let key = create_key(&conn, 1, "a key").expect("issues a key");
    let token = credential::mint_token();
    open_session(&conn, 1, &token, None, None).expect("opens a session");

    let (named, _) = by_name(&conn, "local").expect("reads").expect("exists");
    assert!(named.can_stamp, "by_name");
    let keyed = by_api_key(&conn, &key).expect("reads").expect("exists");
    assert!(keyed.can_stamp, "by_api_key");
    let sessioned = session_owner(&conn, &token)
        .expect("reads")
        .expect("exists");
    assert!(sessioned.can_stamp, "session_owner");
    let identified = by_id(&conn, 1).expect("reads").expect("exists");
    assert!(identified.can_stamp, "by_id");
    let listed = list(&conn).expect("reads");
    assert!(listed[0].0.can_stamp, "list");
}

/// O266: the lookup itself refuses an expired session, so one is refused even
/// where its sweep cannot run, as when another connection holds the store's
/// write lock.
#[test]
fn an_expired_session_is_refused_where_its_sweep_cannot_run() {
    let dir = crate::tests::tempdir("account-expired-locked");
    let path = dir.join("library.db");
    let library = Library::open(&path).expect("creates the store");
    let conn = library.conn();
    let token = credential::mint_token();
    conn.execute(
        "INSERT INTO session (token_sha256, user_id, expires)
         VALUES (?1, 1, datetime('now', '-1 hour'))",
        [credential::token_sha256(&token)],
    )
    .expect("inserts");
    // So the sweep fails at once, not after the store's busy timeout.
    conn.busy_timeout(std::time::Duration::ZERO)
        .expect("sets the timeout");
    let holder = rusqlite::Connection::open(&path).expect("another connection");
    holder
        .execute_batch("BEGIN IMMEDIATE")
        .expect("takes the write lock");

    let found = session_owner(&conn, &token).map(|found| found.map(|account| account.id));
    holder.execute_batch("ROLLBACK").expect("releases the lock");
    let left: i64 = conn
        .query_row("SELECT COUNT(*) FROM session", [], |row| row.get(0))
        .expect("counts");

    assert_eq!(
        (found, left),
        (Ok(None), 1),
        "(the lookup, the sessions left): refused, and the sweep did not run"
    );
}

/// O272: forgetting the failures of a pair that has none writes nothing, so a
/// plain `Authorization: Basic` request takes no write lock. Here it is
/// answered while another connection holds that lock, which a `DELETE` takes
/// even where it matches nothing. The address's own failure, which a success
/// never forgets, is not the pair's.
#[test]
fn clearing_a_pair_with_no_failures_writes_nothing() {
    let dir = crate::tests::tempdir("account-clear-nothing");
    let path = dir.join("library.db");
    let library = Library::open(&path).expect("creates the store");
    let conn = library.conn();
    let key = attempt_key("203.0.113.9", "alice");
    note_failure(&conn, &address_key("203.0.113.9")).expect("records the address's failure");
    // So a write fails at once, not after the store's busy timeout.
    conn.busy_timeout(std::time::Duration::ZERO)
        .expect("sets the timeout");
    let holder = rusqlite::Connection::open(&path).expect("another connection");
    holder
        .execute_batch("BEGIN IMMEDIATE")
        .expect("takes the write lock");

    let cleared = clear_failures(&conn, &key);
    holder.execute_batch("ROLLBACK").expect("releases the lock");

    assert_eq!(cleared, Ok(()));
}

/// O272: a sweep that finds no visitor to delete takes no write lock, as every
/// server runs one each hour. Here it is answered while another connection
/// holds that lock, beside a visitor and an ordinary account who both stay.
#[test]
fn a_sweep_with_no_visitor_to_delete_writes_nothing() {
    let dir = crate::tests::tempdir("account-sweep-nobody");
    let path = dir.join("library.db");
    let library = Library::open(&path).expect("creates the store");
    let conn = library.conn();
    a_visitor(&conn, "staying");
    // So a write fails at once, not after the store's busy timeout.
    conn.busy_timeout(std::time::Duration::ZERO)
        .expect("sets the timeout");
    let holder = rusqlite::Connection::open(&path).expect("another connection");
    holder
        .execute_batch("BEGIN IMMEDIATE")
        .expect("takes the write lock");

    let swept = sweep_visitors(&conn, library.progress_order());
    holder.execute_batch("ROLLBACK").expect("releases the lock");

    assert_eq!(swept, Ok(0));
}

/// O272: with the write lock free, looking up a live session still slides it:
/// `last_seen` to now and `expires` a whole lifetime on.
#[test]
fn looking_up_a_live_session_slides_it() {
    let library = library();
    let conn = library.conn();
    let token = credential::mint_token();
    conn.execute(
        "INSERT INTO session (token_sha256, user_id, expires, last_seen)
         VALUES (?1, 1, datetime('now', '+1 day'), '2000-01-01 00:00:00')",
        [credential::token_sha256(&token)],
    )
    .expect("inserts");
    let now: String = conn
        .query_row("SELECT datetime('now')", [], |row| row.get(0))
        .expect("reads the clock");

    session_owner(&conn, &token)
        .expect("reads")
        .expect("resolves");
    let (last_seen, slid): (String, bool) = conn
        .query_row(
            "SELECT last_seen, expires > datetime('now', ?1) FROM session",
            [format!("+{} days", SESSION_DAYS - 1)],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .expect("reads the session");

    assert!(
        last_seen >= now && slid,
        "(last_seen, expires slid): ({last_seen}, {slid}), the clock read {now} first"
    );
}

/// O272: a lookup whose slide the write lock refused leaves the shared
/// connection waiting for that lock as before, so the next write on it waits
/// for a holder that lets go rather than failing at once.
#[test]
fn a_refused_slide_leaves_the_connection_waiting_for_the_lock_as_before() {
    let dir = crate::tests::tempdir("account-slide-restores");
    let path = dir.join("library.db");
    let library = Library::open(&path).expect("creates the store");
    let conn = library.conn();
    let token = credential::mint_token();
    open_session(&conn, 1, &token, None, None).expect("opens a session");
    let holder = rusqlite::Connection::open(&path).expect("another connection");
    holder
        .execute_batch("BEGIN IMMEDIATE")
        .expect("takes the write lock");

    session_owner(&conn, &token)
        .expect("reads")
        .expect("resolves");
    let timeout: i64 = conn
        .query_row("PRAGMA busy_timeout", [], |row| row.get(0))
        .expect("reads the busy timeout");
    let release = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(300));
        holder.execute_batch("ROLLBACK").expect("releases the lock");
    });
    let later = conn
        .execute("UPDATE session SET user_agent = 'later'", [])
        .map_err(|e| e.to_string());
    release.join().expect("the thread that releases the lock");

    assert_eq!(
        (timeout, later),
        (
            i64::try_from(crate::BUSY_TIMEOUT.as_millis()).expect("fits"),
            Ok(1)
        ),
        "(the busy timeout in ms, a write while the lock is held for 300 ms more)"
    );
}

#[test]
fn session_owner_checked_sets_needs_slide_only_past_throttle_window() {
    let lib = crate::Library::open_in_memory().expect("opens");
    let conn = lib.conn();
    let token = crate::credential::mint_token();
    open_session(&conn, 1, &token, None, None).expect("opens session");

    let fresh = session_owner_checked(&conn, &token)
        .expect("checks fresh")
        .expect("found");
    assert_eq!(fresh.account.id, 1);
    assert!(!fresh.needs_slide, "fresh session does not need slide");

    let hashed = crate::credential::token_sha256(&token);
    conn.execute(
        "UPDATE session SET last_seen = datetime('now', '-16 minutes') WHERE token_sha256 = ?1",
        rusqlite::params![hashed],
    )
    .expect("backdates last_seen");

    let stale = session_owner_checked(&conn, &token)
        .expect("checks stale")
        .expect("found");
    assert!(stale.needs_slide, "session older than 15m needs slide");

    assert!(slide_session(&conn, &token), "slides");
    let slid = session_owner_checked(&conn, &token)
        .expect("checks after slide")
        .expect("found");
    assert!(!slid.needs_slide, "slid session is fresh again");

    conn.execute(
        "UPDATE session SET last_seen = datetime('now', '+30 days')",
        [],
    )
    .expect("puts last_seen ahead, as a clock since set back leaves it");
    let ahead = session_owner_checked(&conn, &token)
        .expect("checks ahead")
        .expect("found");
    assert!(
        ahead.needs_slide,
        "a session last seen ahead of the clock needs slide"
    );

    close_session(&conn, &token).expect("logs out");
    assert!(
        session_owner_checked(&conn, &token)
            .expect("checks logged out")
            .is_none(),
        "logout takes effect immediately"
    );
}

/// Set when `token`'s session was last used: `ago` is an SQLite modifier.
fn last_seen(conn: &rusqlite::Connection, token: &str, ago: &str) {
    let changed = conn
        .execute(
            "UPDATE session SET last_seen = datetime('now', ?2) WHERE token_sha256 = ?1",
            [&credential::token_sha256(token), ago],
        )
        .expect("backdates the session");
    assert_eq!(changed, 1, "no session to backdate");
}

/// A visitor whose session holds `token`, answered by its account's id.
fn a_visitor(conn: &rusqlite::Connection, token: &str) -> i64 {
    assert_eq!(
        open_visit(
            conn,
            &ProgressOrder::default(),
            token,
            None,
            None,
            VISITORS_AT_MOST
        ),
        Ok(Visit::Opened)
    );
    owner(conn, token)
}

/// The account `token`'s session belongs to.
fn owner(conn: &rusqlite::Connection, token: &str) -> i64 {
    session_owner_checked(conn, token)
        .expect("reads")
        .expect("a live session")
        .account
        .id
}

fn exists(conn: &rusqlite::Connection, id: i64) -> bool {
    by_id(conn, id).expect("reads").is_some()
}

/// Gives account `id` a position in a work, which is something saved.
fn has_a_place(conn: &rusqlite::Connection, id: i64) {
    let work = a_work(conn);
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (?1, ?2, 'raw', 3)",
        [id, work],
    )
    .expect("records a position");
}

/// Every table with a `user_id`, by name.
fn owned_by_an_account(conn: &rusqlite::Connection) -> Vec<String> {
    conn.prepare(
        "SELECT m.name FROM sqlite_master m, pragma_table_info(m.name) c
          WHERE m.type = 'table' AND c.name = 'user_id' ORDER BY m.name",
    )
    .expect("prepares")
    .query_map([], |row| row.get(0))
    .expect("lists the tables")
    .collect::<rusqlite::Result<_>>()
    .expect("reads the tables")
}

#[test]
fn a_visit_is_a_locked_reader_with_a_session() {
    let library = claimed_library();
    let conn = library.conn();

    let opened = open_visit(
        &conn,
        library.progress_order(),
        "t",
        Some("a browser"),
        Some("203.0.113.9"),
        VISITORS_AT_MOST,
    );
    assert_eq!(opened, Ok(Visit::Opened));

    let account = session_owner(&conn, "t").expect("reads").expect("exists");
    assert!(account.visitor);
    assert_eq!(account.role, "user");
    assert!(account.can_stream);
    assert!(!account.can_download);
    assert!(!account.can_stamp);
    assert_eq!(access_for(&conn, account.id), Ok(Access::Every));
    let (named, stored) = by_name(&conn, &account.name)
        .expect("reads")
        .expect("exists");
    assert_eq!(named, account);
    assert_eq!(stored, credential::LOCKED);
    let sessions = sessions_of(&conn, account.id, Some("t")).expect("lists");
    assert_eq!(sessions.len(), 1);
    assert_eq!(sessions[0].user_agent.as_deref(), Some("a browser"));
    assert_eq!(sessions[0].ip.as_deref(), Some("203.0.113.9"));

    let seeded = by_id(&conn, 1).expect("reads").expect("exists");
    assert!(!seeded.visitor, "an ordinary account carries the mark");
}

/// An account whose session could not be written is one nobody can reach.
#[test]
fn a_visit_that_cannot_open_its_session_leaves_no_account() {
    let library = claimed_library();
    let conn = library.conn();
    conn.execute_batch(
        "CREATE TRIGGER no_session BEFORE INSERT ON session
         BEGIN SELECT RAISE(ABORT, 'no session'); END",
    )
    .expect("stops every session");

    open_visit(
        &conn,
        library.progress_order(),
        "t",
        None,
        None,
        VISITORS_AT_MOST,
    )
    .expect_err("the session is refused");

    assert_eq!(visitors(&conn), Ok(0));
}

#[test]
fn visits_stop_at_the_ceiling() {
    let library = claimed_library();
    let conn = library.conn();
    for nth in 0..VISITORS_AT_MOST {
        a_visitor(&conn, &nth.to_string());
    }

    assert_eq!(
        open_visit(
            &conn,
            library.progress_order(),
            "t",
            None,
            None,
            VISITORS_AT_MOST
        ),
        Ok(Visit::Full)
    );
    assert_eq!(visitors(&conn), Ok(500));
    assert!(session_owner(&conn, "t").expect("reads").is_none());

    // Past their time and not yet swept, for want of an hour gone by.
    last_seen(&conn, "7", "-2 hours");
    let gone = owner(&conn, "7");
    a_visitor(&conn, "next");
    assert_eq!(visitors(&conn), Ok(500));
    assert!(!exists(&conn, gone), "the room was somebody else's");
    assert_eq!(
        open_visit(
            &conn,
            library.progress_order(),
            "t",
            None,
            None,
            VISITORS_AT_MOST
        ),
        Ok(Visit::Full)
    );
}

/// What a visit from `ip` comes to, its session under `token`, on a demo that
/// holds `at_most`.
fn a_visit_from(library: &Library, token: &str, ip: &str, at_most: i64) -> Visit {
    open_visit(
        &library.conn(),
        library.progress_order(),
        token,
        None,
        Some(ip),
        at_most,
    )
    .expect("answers the visit")
}

/// A visitor from `ip` last seen `ago`, answered by its account's id.
fn a_visitor_from(library: &Library, token: &str, ip: &str, ago: &str) -> i64 {
    assert_eq!(
        a_visit_from(library, token, ip, VISITORS_AT_MOST),
        Visit::Opened
    );
    let conn = library.conn();
    last_seen(&conn, token, ago);
    owner(&conn, token)
}

/// `last_seen` is up to a quarter of an hour behind, so a visitor seen 29 minutes
/// ago may have read 14 minutes ago.
#[test]
fn a_full_demo_replaces_the_longest_idle_visitor() {
    let library = claimed_library();
    let idle = a_visitor_from(&library, "idle", "203.0.113.1", "-29 minutes");
    let longest = a_visitor_from(&library, "longest", "203.0.113.2", "-29 minutes");
    let active = a_visitor_from(&library, "active", "203.0.113.3", "-1 minutes");

    assert_eq!(a_visit_from(&library, "new", "203.0.113.9", 3), Visit::Full);
    assert_eq!(visitors(&library.conn()), Ok(3));

    last_seen(&library.conn(), "idle", "-31 minutes");
    last_seen(&library.conn(), "longest", "-40 minutes");
    assert_eq!(
        a_visit_from(&library, "new", "203.0.113.9", 3),
        Visit::Opened
    );

    let conn = library.conn();
    assert_eq!(visitors(&conn), Ok(3));
    assert!(!exists(&conn, longest), "the longest idle was kept");
    assert!(exists(&conn, idle), "one idle for less was replaced");
    assert!(exists(&conn, active), "an active one was replaced");
}

#[test]
fn a_newcomer_replaces_a_visitor_from_their_own_address_first() {
    let library = claimed_library();
    let other = a_visitor_from(&library, "other", "203.0.113.1", "-50 minutes");
    let own = a_visitor_from(&library, "own", "203.0.113.9", "-40 minutes");

    assert_eq!(
        a_visit_from(&library, "new", "203.0.113.9", 2),
        Visit::Opened
    );

    assert!(!exists(&library.conn(), own), "their own was kept");
    assert!(exists(&library.conn(), other), "another's was replaced");
}

/// An address that keeps its visitors active would otherwise push out everyone
/// else's, one press at a time.
#[test]
fn an_address_whose_visitors_are_all_active_replaces_nobody_elses() {
    let library = claimed_library();
    let other = a_visitor_from(&library, "other", "203.0.113.1", "-50 minutes");
    a_visitor_from(&library, "own", "203.0.113.9", "-1 minutes");

    assert_eq!(a_visit_from(&library, "new", "203.0.113.9", 2), Visit::Full);

    assert!(exists(&library.conn(), other), "another's was replaced");
    assert_eq!(visitors(&library.conn()), Ok(2));
}

/// Fills `ip`'s share of a demo that holds `at_most`, which is `share`, and
/// checks that it ends there while the demo has room.
#[track_caller]
fn an_address_holds(at_most: i64, share: i64) {
    let library = claimed_library();
    let held = "203.0.113.9";
    for nth in 0..share {
        assert_eq!(
            a_visit_from(&library, &nth.to_string(), held, at_most),
            Visit::Opened,
            "visitor {nth} of {share}"
        );
    }

    assert_eq!(a_visit_from(&library, "over", held, at_most), Visit::Full);
    assert_eq!(
        a_visit_from(&library, "elsewhere", "203.0.113.1", at_most),
        Visit::Opened
    );

    let idle = owner(&library.conn(), "3");
    last_seen(&library.conn(), "3", "-31 minutes");
    assert_eq!(a_visit_from(&library, "over", held, at_most), Visit::Opened);
    assert!(!exists(&library.conn(), idle), "the address holds one more");
    assert_eq!(visitors(&library.conn()), Ok(share + 1));
}

#[test]
fn one_address_holds_a_tenth_of_the_places() {
    an_address_holds(VISITORS_AT_MOST, 50);
}

#[test]
fn a_small_demo_lets_one_address_hold_ten() {
    an_address_holds(40, 10);
}

/// The replacement and the limit on visits must mean one thing by an address, or
/// what one of them counts together the other lets through apart.
#[test]
fn a_replacement_takes_an_address_as_the_visit_limit_does() {
    for (theirs, newcomers, same) in [
        ("2001:db8:0:1::1", "2001:db8:0:1:ffff::2", true),
        ("2001:db8:0:1::1", "2001:db8:0:2::1", false),
        ("203.0.113.9", "::ffff:203.0.113.9", true),
        ("203.0.113.9", "203.0.113.8", false),
    ] {
        let library = claimed_library();
        let own = a_visitor_from(&library, "own", theirs, "-40 minutes");
        let other = a_visitor_from(&library, "other", "198.51.100.1", "-50 minutes");

        assert_eq!(a_visit_from(&library, "new", newcomers, 2), Visit::Opened);

        let conn = library.conn();
        let kept = (exists(&conn, own), exists(&conn, other));
        assert_eq!(kept, (!same, same), "{theirs} and {newcomers}");
    }
}

/// A visitor whose address is not known is from nobody's, a newcomer's whose
/// address is not known either included.
#[test]
fn a_visitor_of_no_known_address_is_from_no_address() {
    let library = claimed_library();
    let unknown = a_visitor(&library.conn(), "unknown");
    last_seen(&library.conn(), "unknown", "-40 minutes");
    let known = a_visitor_from(&library, "known", "203.0.113.1", "-50 minutes");
    let conn = library.conn();

    let opened = open_visit(&conn, library.progress_order(), "new", None, None, 2);

    assert_eq!(opened, Ok(Visit::Opened));
    assert!(!exists(&conn, known), "the longest idle of all was kept");
    assert!(exists(&conn, unknown));
}

#[test]
fn a_replacement_spares_ordinary_accounts() {
    let library = claimed_library();
    let reader = {
        let conn = library.conn();
        let reader = add(&conn, "reader", "pw", "user").expect("adds");
        open_session(&conn, reader, "reader", None, Some("203.0.113.9")).expect("opens");
        last_seen(&conn, "reader", "-3 days");
        reader
    };
    a_visitor_from(&library, "active", "203.0.113.1", "-1 minutes");

    assert_eq!(a_visit_from(&library, "new", "203.0.113.9", 1), Visit::Full);

    last_seen(&library.conn(), "active", "-40 minutes");
    assert_eq!(
        a_visit_from(&library, "new", "203.0.113.9", 1),
        Visit::Opened
    );
    assert!(exists(&library.conn(), reader), "a reader was replaced");
}

/// One goes for one who comes, so lowering the cap deletes nobody at once, and
/// the number never grows.
#[test]
fn a_demo_over_a_lowered_cap_replaces_one_for_one() {
    let library = claimed_library();
    for (token, ip) in [("a", "203.0.113.1"), ("b", "203.0.113.2")] {
        a_visitor_from(&library, token, ip, "-40 minutes");
    }
    a_visitor_from(&library, "c", "203.0.113.3", "-50 minutes");

    assert_eq!(
        a_visit_from(&library, "new", "203.0.113.9", 1),
        Visit::Opened
    );

    assert_eq!(visitors(&library.conn()), Ok(3));
}

/// A visitor past their time is the one who goes for the newcomer, though the
/// demo then still holds more than the cap.
#[test]
fn whoever_is_swept_from_a_demo_over_its_cap_is_the_one_replaced() {
    let library = claimed_library();
    let past = a_visitor_from(&library, "past", "203.0.113.1", "-3 days");
    let active = a_visitor_from(&library, "active", "203.0.113.2", "-1 minutes");

    assert_eq!(
        a_visit_from(&library, "new", "203.0.113.9", 1),
        Visit::Opened
    );

    assert!(!exists(&library.conn(), past));
    assert!(exists(&library.conn(), active));
    assert_eq!(visitors(&library.conn()), Ok(2));

    let own = a_visitor_from(&library, "own", "203.0.113.8", "-2 hours");
    last_seen(&library.conn(), "active", "-40 minutes");
    assert_eq!(
        a_visit_from(&library, "newer", "203.0.113.8", 1),
        Visit::Opened
    );
    assert!(!exists(&library.conn(), own));
    assert!(exists(&library.conn(), active), "two went for one");
}

/// Room that another address's visitors left is none of this one's while it is
/// over its share.
#[test]
fn an_address_over_a_lowered_share_gains_nothing_from_a_sweep() {
    let library = claimed_library();
    let held = "203.0.113.9";
    for nth in 0..12 {
        a_visitor_from(&library, &nth.to_string(), held, "-1 minutes");
    }
    a_visitor_from(&library, "past", "203.0.113.1", "-3 days");

    assert_eq!(a_visit_from(&library, "new", held, 13), Visit::Full);

    last_seen(&library.conn(), "5", "-2 hours");
    assert_eq!(a_visit_from(&library, "new", held, 13), Visit::Opened);
    assert_eq!(visitors(&library.conn()), Ok(12));
}

/// The replaced visitor goes with the newcomer's account or not at all.
#[test]
fn a_replaced_visitor_goes_only_as_the_newcomer_comes() {
    let library = claimed_library();
    let replaced = a_visitor_from(&library, "replaced", "203.0.113.1", "-40 minutes");
    {
        let conn = library.conn();
        let work = a_work(&conn);
        saves_a_place(&library, &conn, replaced, work).expect("saves");
    }
    library
        .conn()
        .execute_batch(
            "CREATE TRIGGER no_session BEFORE INSERT ON session
             BEGIN SELECT RAISE(ABORT, 'no session'); END",
        )
        .expect("stops every session");

    open_visit(
        &library.conn(),
        library.progress_order(),
        "new",
        None,
        Some("203.0.113.9"),
        1,
    )
    .expect_err("the session is refused");
    assert!(exists(&library.conn(), replaced), "deleted for nobody");
    assert!(library.progress_order().remembers(replaced));

    library
        .conn()
        .execute_batch("DROP TRIGGER no_session")
        .expect("lets sessions be");
    assert_eq!(
        a_visit_from(&library, "new", "203.0.113.9", 1),
        Visit::Opened
    );
    assert!(!exists(&library.conn(), replaced));
    assert!(!library.progress_order().remembers(replaced));
}

#[test]
fn the_sweep_takes_only_idle_visitors() {
    let library = claimed_library();
    let conn = library.conn();
    let idle = a_visitor(&conn, "idle");
    last_seen(&conn, "idle", "-26 hours");
    let recent = a_visitor(&conn, "recent");
    has_a_place(&conn, recent);
    last_seen(&conn, "recent", "-23 hours");
    let reader = add(&conn, "reader", "pw", "user").expect("adds");
    open_session(&conn, reader, "reader", None, None).expect("opens");
    last_seen(&conn, "reader", "-26 hours");
    let sessionless = add(&conn, "sessionless", "pw", "user").expect("adds");
    open_session(&conn, 1, "admin", None, None).expect("opens");
    last_seen(&conn, "admin", "-26 hours");

    assert_eq!(sweep_visitors(&conn, library.progress_order()), Ok(1));

    assert!(!exists(&conn, idle), "the idle visitor was kept");
    for (id, who) in [
        (recent, "a visitor seen within the day"),
        (reader, "an idle ordinary account"),
        (sessionless, "an ordinary account with no session"),
        (1, "the administrator"),
    ] {
        assert!(exists(&conn, id), "the sweep took {who}");
    }
}

/// A use inside the slide window is not written to `last_seen`, so a visitor
/// reading at this moment can look idle for a quarter of an hour longer than the
/// limit: a day for one who saved something, an hour for one who did not.
#[test]
fn a_visit_in_use_outlives_the_slide_window() {
    let library = claimed_library();
    let conn = library.conn();
    let saved = a_visitor(&conn, "saved");
    has_a_place(&conn, saved);
    let unused = a_visitor(&conn, "unused");

    last_seen(&conn, "saved", "-1454 minutes");
    last_seen(&conn, "unused", "-74 minutes");
    assert_eq!(sweep_visitors(&conn, library.progress_order()), Ok(0));

    last_seen(&conn, "unused", "-76 minutes");
    assert_eq!(sweep_visitors(&conn, library.progress_order()), Ok(1));
    assert!(!exists(&conn, unused), "an unused visitor past the hour");

    last_seen(&conn, "saved", "-1456 minutes");
    assert_eq!(sweep_visitors(&conn, library.progress_order()), Ok(1));
    assert!(!exists(&conn, saved), "a visitor past the day");
}

/// One row in any table of [`SAVED_BY_A_READER`] is something to come back to.
#[test]
fn whatever_a_visitor_saved_keeps_the_account_for_the_day() {
    let library = claimed_library();
    let conn = library.conn();
    let work = a_work(&conn);
    conn.execute_batch(
        "INSERT INTO library (id, name) VALUES (70, 'Manga');
         INSERT INTO series (id, sort_title) VALUES (71, 'Alpha');",
    )
    .expect("adds a library and a series");
    let rows = [
        (
            "progress",
            format!("(user_id, work_id, edition, slot) VALUES (?1, {work}, 'raw', 3)"),
        ),
        (
            "progress_clear",
            format!("(user_id, work_id, clear_id) VALUES (?1, {work}, 'c')"),
        ),
        (
            "note",
            format!(
                "(user_id, id, work_id, edition, slot, body, created, updated)
                 VALUES (?1, 'n', {work}, 'raw', 3, 'hi', '2026-01-01', '2026-01-01')"
            ),
        ),
        (
            "reading_direction_global",
            "(user_id, direction, revision) VALUES (?1, 'ltr', 1)".into(),
        ),
        (
            "reading_direction_library",
            "(user_id, target_id, direction, revision) VALUES (?1, 70, 'ltr', 1)".into(),
        ),
        (
            "reading_direction_series",
            "(user_id, target_id, direction, revision) VALUES (?1, 71, 'ltr', 1)".into(),
        ),
        (
            "reading_direction_work",
            format!("(user_id, target_id, direction, revision) VALUES (?1, {work}, 'ltr', 1)"),
        ),
        (
            "reading_direction_writer",
            "(user_id, writer, sequence) VALUES (?1, 'w', 1)".into(),
        ),
        (
            "library_arrangement",
            "(user_id, revision, last_group_id) VALUES (?1, 1, 0)".into(),
        ),
        (
            "library_group",
            "(user_id, id, name, position) VALUES (?1, 1, 'g', 0)".into(),
        ),
        (
            "library_place",
            "(user_id, library_id, position) VALUES (?1, 70, 0)".into(),
        ),
    ];
    assert_eq!(rows.each_ref().map(|(table, _)| *table), SAVED_BY_A_READER);

    for (table, row) in rows {
        let id = a_visitor(&conn, table);
        conn.execute(&format!("INSERT INTO {table} {row}"), [id])
            .unwrap_or_else(|e| panic!("{table}: {e}"));
        last_seen(&conn, table, "-23 hours");
        assert_eq!(
            sweep_visitors(&conn, library.progress_order()),
            Ok(0),
            "{table}"
        );
        conn.execute(&format!("DELETE FROM {table}"), [])
            .expect("deletes the row");
        assert_eq!(
            sweep_visitors(&conn, library.progress_order()),
            Ok(1),
            "{table}, once its row is gone"
        );
    }
}

/// A new table that holds something of an account's by `user_id` is either what
/// its reader saves, and belongs in [`SAVED_BY_A_READER`], or is not, and
/// belongs here.
#[test]
fn every_table_of_an_accounts_is_known_as_saved_or_not() {
    let library = library();
    let conn = library.conn();
    let mut known = SAVED_BY_A_READER.to_vec();
    known.extend(["api_key", "session", "user_library"]);
    known.sort_unstable();

    assert_eq!(owned_by_an_account(&conn), known);
}

/// Saves `slot` as the latest place of account `id` in `work`, the way a server
/// does, so that `library`'s order remembers it.
fn saves_a_place(
    library: &Library,
    conn: &rusqlite::Connection,
    id: i64,
    work: i64,
) -> Result<crate::state::Landed, String> {
    crate::state::put_progress_in_order(
        conn,
        library.progress_order(),
        crate::state::Arrival::next(),
        work,
        id,
        &crate::Progress {
            edition: "raw".to_string(),
            slot: 3,
        },
        crate::state::Numbering::Store,
    )
}

/// The order of a reader's saves is kept in memory for the life of the process,
/// and a visitor's id is never used again, so each deleted visitor would leave
/// entries that nothing ever reads. An account that is kept keeps its own.
#[test]
fn a_deleted_visitors_saves_are_forgotten() {
    let library = claimed_library();
    let conn = library.conn();
    let work = a_work(&conn);
    let reader = add(&conn, "reader", "pw", "user").expect("adds");
    open_session(&conn, reader, "reader", None, None).expect("opens");
    let [leaving, idle, replaced, staying] =
        ["leaving", "idle", "replaced", "staying"].map(|token| a_visitor(&conn, token));
    let known = |ids: &[i64]| -> Vec<bool> {
        ids.iter()
            .map(|id| library.progress_order().remembers(*id))
            .collect()
    };
    let everybody = [reader, leaving, idle, replaced, staying];
    for id in everybody {
        saves_a_place(&library, &conn, id, work).expect("saves");
    }
    assert_eq!(known(&everybody), [true; 5]);

    assert_eq!(
        end_visit(&conn, library.progress_order(), "leaving"),
        Ok(true)
    );
    assert_eq!(known(&everybody), [true, false, true, true, true]);
    assert_eq!(
        end_visit(&conn, library.progress_order(), "reader"),
        Ok(false)
    );

    last_seen(&conn, "idle", "-26 hours");
    assert_eq!(sweep_visitors(&conn, library.progress_order()), Ok(1));
    assert_eq!(known(&everybody), [true, false, false, true, true]);

    // An address at its share, all active: what the sweep for it deletes comes
    // back with the refusal, and so must what is remembered of it.
    last_seen(&conn, "replaced", "-26 hours");
    let ask = |token: &str, ip: &str| {
        open_visit(&conn, library.progress_order(), token, None, Some(ip), 12)
    };
    for nth in 0..ADDRESS_SHARE_AT_LEAST {
        assert_eq!(ask(&nth.to_string(), "203.0.113.9"), Ok(Visit::Opened));
    }
    assert_eq!(ask("next", "203.0.113.9"), Ok(Visit::Full));
    assert!(exists(&conn, replaced));
    assert_eq!(known(&everybody), [true, false, false, true, true]);
    assert_eq!(ask("next", "203.0.113.1"), Ok(Visit::Opened));
    assert!(!exists(&conn, replaced));
    assert_eq!(known(&everybody), [true, false, false, false, true]);
}

/// A save let in before its visitor was deleted can reach the store after. The
/// store refuses it, and it is not remembered either.
#[test]
fn a_save_after_its_visitor_is_deleted_leaves_nothing() {
    let library = claimed_library();
    let conn = library.conn();
    let work = a_work(&conn);
    let gone = a_visitor(&conn, "gone");
    saves_a_place(&library, &conn, gone, work).expect("saves");
    assert_eq!(end_visit(&conn, library.progress_order(), "gone"), Ok(true));

    let why = saves_a_place(&library, &conn, gone, work).expect_err("refuses");

    assert!(why.contains("FOREIGN KEY"), "{why}");
    assert!(!library.progress_order().remembers(gone));
    let rows: i64 = conn
        .query_row("SELECT COUNT(*) FROM progress", [], |row| row.get(0))
        .expect("counts");
    assert_eq!(rows, 0);
}

#[test]
fn a_visitor_with_no_session_is_swept() {
    let library = claimed_library();
    let conn = library.conn();
    let id = a_visitor(&conn, "t");
    close_session(&conn, "t").expect("closes");

    assert_eq!(sweep_visitors(&conn, library.progress_order()), Ok(1));
    assert!(!exists(&conn, id));
}

/// A visitor's account goes with everything in it: no table keeps a row of theirs.
#[test]
fn a_deleted_visitor_leaves_no_row() {
    let library = claimed_library();
    let conn = library.conn();
    let work = a_work(&conn);
    // Asked of the schema, since the rows below are in three of the tables only.
    let references: Vec<(String, String, String)> = conn
        .prepare(
            "SELECT m.name, k.\"from\", k.on_delete
               FROM sqlite_master m, pragma_foreign_key_list(m.name) k
              WHERE m.type = 'table' AND k.\"table\" = 'user'",
        )
        .expect("prepares")
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
        .expect("lists the references")
        .collect::<rusqlite::Result<_>>()
        .expect("reads the references");
    for (table, column, on_delete) in &references {
        assert!(
            matches!(on_delete.as_str(), "CASCADE" | "SET NULL"),
            "`{table}.{column}` holds a deleted account: {on_delete}"
        );
    }
    for table in owned_by_an_account(&conn) {
        assert!(
            references.iter().any(|(from, column, on_delete)| {
                *from == table && column == "user_id" && on_delete == "CASCADE"
            }),
            "`{table}` keeps a deleted account's rows"
        );
    }
    let id = a_visitor(&conn, "first");
    conn.execute(
        "INSERT INTO progress (user_id, work_id, edition, slot) VALUES (?1, ?2, 'raw', 3)",
        rusqlite::params![id, work],
    )
    .expect("records a position");
    conn.execute(
        "INSERT INTO note (id, user_id, work_id, edition, slot, body, created, updated)
         VALUES ('n1', ?1, ?2, 'raw', 3, 'hi', '2026-01-01', '2026-01-01')",
        rusqlite::params![id, work],
    )
    .expect("records a note");
    last_seen(&conn, "first", "-26 hours");

    let owned = owned_by_an_account(&conn);
    let held = |table: &str| -> i64 {
        conn.query_row(
            &format!("SELECT COUNT(*) FROM \"{table}\" WHERE user_id = ?1"),
            [id],
            |row| row.get(0),
        )
        .expect("counts")
    };
    for table in ["progress", "note", "session"] {
        assert!(owned.iter().any(|name| name == table), "{owned:?}");
        assert_eq!(held(table), 1, "`{table}` held nothing to delete");
    }

    assert_eq!(sweep_visitors(&conn, library.progress_order()), Ok(1));
    for table in &owned {
        assert_eq!(held(table), 0, "`{table}` kept a row");
    }
}

/// A request a visitor left open writes by the visitor's id, so nobody else may
/// have that id: neither the next visitor nor an ordinary account.
#[test]
fn an_id_a_visitor_had_is_never_given_again() {
    let library = claimed_library();
    let conn = library.conn();
    open_session(&conn, 1, "admin", None, None).expect("opens");
    let admin = Caller {
        id: 1,
        shown: Shown::Session("admin".to_string()),
    };
    let swept = a_visitor(&conn, "swept");
    last_seen(&conn, "swept", "-26 hours");
    assert_eq!(sweep_visitors(&conn, library.progress_order()), Ok(1));
    let left = a_visitor(&conn, "left");
    assert_eq!(end_visit(&conn, library.progress_order(), "left"), Ok(true));
    let added = add(&conn, "added", "pw", "user").expect("adds");
    let last = a_visitor(&conn, "last");
    assert_eq!(end_visit(&conn, library.progress_order(), "last"), Ok(true));
    let asked = add_as(&conn, &admin, "asked", "pw", "user").expect("adds");
    let staying = a_visitor(&conn, "staying");

    let given = [1, swept, left, added, last, asked, staying];
    assert!(given.is_sorted_by(|a, b| a < b), "{given:?}");
}

/// A server that never let a visitor in numbers its accounts as SQLite does,
/// the highest id given again once its account is removed.
#[test]
fn a_store_without_visitors_numbers_accounts_as_sqlite_does() {
    let library = claimed_library();
    let conn = library.conn();
    let plain = claimed_library();
    let plain = plain.conn();
    let by_sqlite = |name: &str| {
        plain
            .execute(
                "INSERT INTO user (name, password_hash, role) VALUES (?1, 'x', 'user')",
                [name],
            )
            .expect("inserts");
        plain.last_insert_rowid()
    };

    for (name, removed) in [
        ("a", false),
        ("b", true),
        ("c", true),
        ("d", false),
        ("e", false),
    ] {
        let id = add(&conn, name, "pw", "user").expect("adds");
        assert_eq!(id, by_sqlite(name), "{name}");
        if removed {
            remove(&conn, id).expect("removes");
            plain
                .execute("DELETE FROM user WHERE id = ?1", [id])
                .expect("deletes");
        }
    }
}

#[test]
fn ending_a_visit_deletes_only_a_visitor() {
    let library = claimed_library();
    let conn = library.conn();
    let leaving = a_visitor(&conn, "leaving");
    let staying = a_visitor(&conn, "staying");
    let reader = add(&conn, "reader", "pw", "user").expect("adds");
    open_session(&conn, reader, "reader", None, None).expect("opens");

    assert_eq!(
        end_visit(&conn, library.progress_order(), "leaving"),
        Ok(true)
    );
    assert!(!exists(&conn, leaving));
    assert_eq!(owner(&conn, "staying"), staying);

    assert_eq!(
        end_visit(&conn, library.progress_order(), "reader"),
        Ok(false)
    );
    assert_eq!(owner(&conn, "reader"), reader);

    assert_eq!(
        end_visit(&conn, library.progress_order(), "nobody's"),
        Ok(false)
    );
}

/// A visitor holds the locked password, which is also what marks an account
/// nobody has claimed, and claiming one would make a stranger administrator.
#[test]
fn a_visitor_is_never_promoted() {
    let library = library();
    let conn = library.conn();
    promote(&conn, "davey", "a password", "admin").expect("promotes");
    let id = a_visitor(&conn, "t");

    let why = unclaimed(&conn).expect_err("a visitor is not unclaimed");
    assert!(why.contains("already has a password"), "{why}");
    // The write refuses for itself, whatever the read before it answered.
    let refused =
        take_unclaimed(&conn, id, "someone-else", "a hash", "admin").expect_err("refuses");
    assert!(matches!(&refused, WriteError::Refused(_)), "{refused:?}");

    let visitor = by_id(&conn, id).expect("reads").expect("exists");
    assert_eq!(visitor.role, "user");
    assert!(visitor.visitor);
}

#[test]
fn the_account_list_leaves_visitors_out() {
    let library = claimed_library();
    let conn = library.conn();
    let reader = add(&conn, "reader", "pw", "user").expect("adds");
    a_visitor(&conn, "t");

    let listed = list(&conn).expect("lists");
    let ids: Vec<i64> = listed.iter().map(|(account, _)| account.id).collect();
    assert_eq!(ids, [1, reader]);
    assert_eq!(visitors(&conn), Ok(1));
}

/// Every wrong password counted against account `id`, whatever its window.
fn counted(conn: &rusqlite::Connection, id: i64) -> i64 {
    conn.query_row(
        "SELECT COUNT(*) FROM login_attempt WHERE key = ?1",
        [account_key(id)],
        |row| row.get(0),
    )
    .expect("counts")
}

/// The count is in a table that the account's deletion does not reach.
#[test]
fn ending_a_visit_forgets_its_wrong_passwords() {
    let library = claimed_library();
    let conn = library.conn();
    let staying = a_visitor(&conn, "staying");
    let leaving = a_visitor(&conn, "leaving");
    for id in [1, staying, leaving] {
        note_account_failure(&conn, id).expect("counts");
    }

    assert_eq!(
        end_visit(&conn, library.progress_order(), "leaving"),
        Ok(true)
    );

    assert_eq!(counted(&conn, leaving), 0);
    assert_eq!(counted(&conn, staying), 1, "another visitor's count went");
    assert_eq!(counted(&conn, 1), 1, "the administrator's count went");
}

/// [`ending_a_visit_forgets_its_wrong_passwords`], for each visitor the sweep
/// takes.
#[test]
fn the_sweep_forgets_the_wrong_passwords_of_each_visitor_it_takes() {
    let library = claimed_library();
    let conn = library.conn();
    let recent = a_visitor(&conn, "recent");
    let idle = [a_visitor(&conn, "one"), a_visitor(&conn, "two")];
    for token in ["one", "two"] {
        last_seen(&conn, token, "-26 hours");
    }
    for id in [1, recent, idle[0], idle[1]] {
        note_account_failure(&conn, id).expect("counts");
    }

    assert_eq!(sweep_visitors(&conn, library.progress_order()), Ok(2));

    assert_eq!(idle.map(|id| counted(&conn, id)), [0, 0]);
    assert_eq!(counted(&conn, recent), 1, "a visitor kept lost its count");
    assert_eq!(counted(&conn, 1), 1, "the administrator's count went");
}

/// A visitor made an administrator would be one that no list shows and no sweep
/// deletes, and one given a password would outlast its session. No field is an
/// exception, and neither is a caller.
#[test]
fn a_visitors_account_cannot_be_edited() {
    let library = claimed_library();
    let conn = library.conn();
    conn.execute("INSERT INTO library (id, name) VALUES (70, 'Manga')", [])
        .expect("adds a library");
    let id = a_visitor(&conn, "t");
    let stored = || {
        let account = by_id(&conn, id).expect("reads").expect("exists");
        let (_, hash) = by_name(&conn, &account.name)
            .expect("reads")
            .expect("exists");
        let sessions = sessions_of(&conn, id, None).expect("lists").len();
        (account, hash, access_for(&conn, id), sessions)
    };
    let before = stored();

    let patches = [
        Patch {
            name: Some("somebody".to_string()),
            ..Patch::default()
        },
        Patch {
            role: Some("admin".to_string()),
            ..Patch::default()
        },
        Patch {
            can_download: Some(true),
            ..Patch::default()
        },
        Patch {
            can_stream: Some(false),
            ..Patch::default()
        },
        Patch {
            can_stamp: Some(true),
            ..Patch::default()
        },
        Patch {
            grant: Some(Grant::Every),
            ..Patch::default()
        },
        Patch {
            grant: Some(Grant::Libraries(vec![70])),
            ..Patch::default()
        },
        Patch {
            password: Some("a password".to_string()),
            ..Patch::default()
        },
    ];
    for patch in patches {
        for acting_as in [None, Some(1)] {
            let refused = update(&conn, id, &patch, acting_as).expect_err("refuses");
            assert!(
                matches!(&refused, WriteError::Refused(why) if why.contains("demo visitor")),
                "{patch:?}: {refused:?}"
            );
            assert_eq!(stored(), before, "{patch:?} was written");
        }
    }

    for refused in [
        set_password(&conn, id, "a password", None).map(|_| ()),
        grant_library(&conn, id, 70).map(|_| ()),
    ] {
        let why = refused.expect_err("refuses");
        assert!(why.contains("demo visitor"), "{why}");
        assert_eq!(stored(), before, "{why}, but it was written");
    }
}
