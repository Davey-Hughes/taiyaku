use rusqlite::{Connection, TransactionBehavior};
use serde_json::{Value, json};

use super::{
    Arrangement, GROUP_COUNT_LIMIT, Group, Item, Placed, Save, SaveError, arranged_status, check,
    current, group_libraries, save,
};
use crate::test_support::{plant_arrangement, plant_arrangement_contract};
use crate::{Library, account, schema};

const CONTRACT: &str = include_str!("../../../../docs/contracts/library-arrangement.json");
const READER: i64 = 7;
const OTHER: i64 = 8;

fn contract() -> Value {
    serde_json::from_str(CONTRACT).expect("the arrangement contract parses")
}

/// The id of the other account's group, which the reader has no group under
/// in the tests that read it.
fn theirs(contract: &Value) -> i64 {
    contract["other"]["group"]["id"]
        .as_i64()
        .expect("the other account's group id")
}

/// A list of ids as the contract writes one.
fn ids(list: &Value) -> Vec<i64> {
    list.as_array()
        .unwrap_or_else(|| panic!("a list of ids: {list}"))
        .iter()
        .map(|id| id.as_i64().unwrap_or_else(|| panic!("an id: {id}")))
        .collect()
}

/// An arrangement as the contract writes one, `{revision, items}`.
fn arrangement_of(shape: &Value) -> Arrangement {
    let items = shape["items"]
        .as_array()
        .unwrap_or_else(|| panic!("an arrangement's items: {shape}"));
    Arrangement {
        revision: shape["revision"]
            .as_i64()
            .unwrap_or_else(|| panic!("an arrangement's revision: {shape}")),
        items: items.iter().map(item_of).collect(),
    }
}

fn item_of(item: &Value) -> Item {
    let id = item["id"]
        .as_i64()
        .unwrap_or_else(|| panic!("an item's id: {item}"));
    match item["kind"].as_str() {
        Some("group") => Item::Group(Group {
            id,
            name: item["name"]
                .as_str()
                .unwrap_or_else(|| panic!("a group's name: {item}"))
                .to_owned(),
            libraries: ids(&item["libraries"]),
        }),
        Some("library") => Item::Library(id),
        kind => panic!("no item kind {kind:?}: {item}"),
    }
}

/// A save as the contract writes one, `{base, items}`, a new group without
/// an id.
fn save_of(shape: &Value) -> Save {
    let items = shape["items"]
        .as_array()
        .unwrap_or_else(|| panic!("a save's items: {shape}"));
    Save {
        base: shape["base"]
            .as_i64()
            .unwrap_or_else(|| panic!("a save's base: {shape}")),
        items: items.iter().map(placed_of).collect(),
    }
}

fn placed_of(item: &Value) -> Placed {
    let id = |id: &Value| {
        id.as_i64()
            .unwrap_or_else(|| panic!("an item's id: {item}"))
    };
    match item["kind"].as_str() {
        Some("group") => Placed::Group {
            id: item.get("id").map(id),
            name: item["name"]
                .as_str()
                .unwrap_or_else(|| panic!("a group's name: {item}"))
                .to_owned(),
            libraries: ids(&item["libraries"]),
        },
        Some("library") => Placed::Library(id(&item["id"])),
        kind => panic!("no item kind {kind:?}: {item}"),
    }
}

/// [`check`], then `save` for the reader in an IMMEDIATE transaction,
/// committed only when the save is accepted, as a route runs them.
fn saved(db: &Library, shape: &Save) -> Result<Arrangement, SaveError> {
    let checked = check(shape).map_err(SaveError::Malformed)?;
    let mut conn = db.conn();
    let access = account::access_for(&conn, READER).expect("reads the reader's access");
    let tx = conn
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .expect("a write transaction");
    let answer = save(&tx, &access, READER, &checked);
    if answer.is_ok() {
        tx.commit().expect("commits an accepted save");
    }
    answer
}

/// How many places the reader holds for library `library`.
fn places_of(conn: &Connection, library: i64) -> i64 {
    conn.query_row(
        "SELECT count(*) FROM library_place WHERE user_id = ?1 AND library_id = ?2",
        [READER, library],
        |row| row.get(0),
    )
    .unwrap_or_else(|e| panic!("counts library {library}'s places: {e}"))
}

/// The contract's fixture with the reader granted `visible`, and `stored` as
/// the reader's arrangement unless it is null.
fn planted(visible: &[i64], stored: &Value) -> Library {
    let db = Library::open_in_memory().expect("open library");
    {
        let conn = db.conn();
        plant_arrangement_contract(&conn, &contract(), visible);
        if !stored.is_null() {
            plant_arrangement(&conn, READER, stored);
        }
    }
    db
}

#[test]
fn upgrade_52_and_reopen() -> Result<(), String> {
    let dir = crate::tests::tempdir("library-arrangement-upgrade");
    let path = dir.path().join("library.db");
    {
        let conn = Connection::open(&path).expect("open pre-upgrade database");
        schema::migrate_to_before_library_arrangement(&conn).expect("migrate to 52");
        assert_eq!(schema::version(&conn).expect("on-disk version"), 52);
        conn.execute_batch(
            "INSERT INTO user (id, name, password_hash, every_library)
               VALUES (7, 'reader', '!', 0), (8, 'other', '!', 0);
             INSERT INTO library (id, name) VALUES (11, 'Volumes'), (12, 'Raw');
             INSERT INTO root (id, path) VALUES (111, '/lib/11'), (112, '/lib/12');
             INSERT INTO library_root (library_id, root_id) VALUES (11, 111), (12, 112);
             INSERT INTO user_library (user_id, library_id) VALUES (7, 11), (7, 12);",
        )
        .expect("two libraries granted to account 7 at version 52");
    }
    let stored = json!({"revision": 3, "items": [
        {"kind": "group", "id": 1, "name": "Manga", "libraries": [11]},
        {"kind": "library", "id": 12},
    ]});

    {
        let db = Library::open(&path)?;
        assert_eq!(
            schema::version(&db.conn()).expect("upgraded version"),
            schema::SCHEMA_VERSION
        );
        let access = account::access_for(&db.read(), READER)?;
        assert_eq!(
            current(&db.read(), &access, READER)?,
            Arrangement {
                revision: 0,
                items: vec![Item::Library(12), Item::Library(11)],
            },
            "nothing stored: both libraries at the top level, by name"
        );
        plant_arrangement(&db.conn(), READER, &stored);
    }

    let db = Library::open(&path)?;
    let access = account::access_for(&db.read(), READER)?;
    assert_eq!(
        current(&db.read(), &access, READER)?,
        arrangement_of(&stored)
    );
    Ok(())
}

#[test]
fn arrangements_follow_the_contract() -> Result<(), String> {
    let contract = contract();
    let cases = contract["arrangements"]
        .as_array()
        .expect("the arrangement cases");
    for case in cases {
        let db = planted(&ids(&case["visible"]), &case["stored"]);
        let conn = db.conn();
        let got = arranged_status(&conn, &account::access_for(&conn, READER)?, READER)?;
        assert_eq!(
            got.arrangement,
            arrangement_of(&case["expect"]),
            "{}",
            case["case"]
        );
        assert_eq!(
            got.libraries.iter().map(|l| l.id).collect::<Vec<_>>(),
            ids(&case["expect"]["libraries"]),
            "{}",
            case["case"]
        );
        assert!(got.restricted, "{}", case["case"]);
    }
    Ok(())
}

#[test]
fn deletion_is_scoped() -> Result<(), String> {
    let contract = contract();
    let case = &contract["arrangements"][1];
    let db = planted(&ids(&case["visible"]), &case["stored"]);
    let conn = db.conn();

    conn.execute("DELETE FROM root WHERE id = 112", [])
        .expect("remove library 12's one directory, which removes library 12");
    let libraries: i64 = conn
        .query_row("SELECT count(*) FROM library WHERE id = 12", [], |row| {
            row.get(0)
        })
        .expect("count library 12");
    assert_eq!(libraries, 0, "library 12 went with its last directory");
    assert_eq!(group_libraries(&conn, READER, 7)?, Some(vec![11]));
    let access = account::access_for(&conn, READER)?;
    assert_eq!(current(&conn, &access, READER)?.revision, 4);

    conn.execute("DELETE FROM user WHERE id = 7", [])
        .expect("delete account 7");
    let left: (i64, i64, i64) = conn
        .query_row(
            "SELECT (SELECT count(*) FROM library_arrangement WHERE user_id = 7),
                    (SELECT count(*) FROM library_group WHERE user_id = 7),
                    (SELECT count(*) FROM library_place WHERE user_id = 7)",
            [],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .expect("count account 7's rows");
    assert_eq!(
        left,
        (0, 0, 0),
        "nothing of account 7's arrangement is left"
    );
    assert_eq!(
        group_libraries(&conn, OTHER, theirs(&contract))?,
        Some(vec![]),
        "account 8's group stands"
    );

    conn.execute_batch(
        "INSERT INTO user (id, name, password_hash, every_library) VALUES (7, 'replacement', '!', 0);
         INSERT INTO user_library (user_id, library_id) VALUES (7, 11);",
    )
    .expect("reuse account 7's id");
    let access = account::access_for(&conn, READER)?;
    assert_eq!(
        current(&conn, &access, READER)?,
        Arrangement {
            revision: 0,
            items: vec![Item::Library(11)],
        },
        "the new account 7 starts with nothing stored"
    );
    Ok(())
}

#[test]
fn a_place_cannot_name_another_accounts_group() {
    let db = planted(&[11], &Value::Null);
    let conn = db.conn();
    let place = "INSERT INTO library_place (user_id, library_id, group_id, position)
                 VALUES (?1, 11, ?2, 0)";
    let group = theirs(&contract());

    let refused = conn
        .execute(place, [READER, group])
        .expect_err("account 7 placed a library in account 8's group");
    assert!(
        matches!(
            &refused,
            rusqlite::Error::SqliteFailure(failure, _)
                if failure.extended_code == rusqlite::ffi::SQLITE_CONSTRAINT_FOREIGNKEY
        ),
        "{refused}"
    );
    conn.execute(place, [OTHER, group])
        .expect("account 8 places a library in its own group");
}

/// The store refuses a group numbered below 1 and a mark below 0, the least
/// id a save gives and the mark of an account that has given none
/// (migration 053's CHECKs), and takes each at that least.
#[test]
fn a_group_id_below_1_and_a_mark_below_0_are_refused() {
    let db = planted(&[11], &Value::Null);
    let conn = db.conn();

    let group = "INSERT INTO library_group (user_id, id, name, position)
                 VALUES (?1, ?2, 'Numbered', 0)";
    let refused = conn
        .execute(group, [READER, 0])
        .expect_err("a group numbered 0 was stored");
    assert!(
        refused.to_string().contains("CHECK constraint failed"),
        "a group numbered 0 is refused by its CHECK: {refused}"
    );
    assert_eq!(
        conn.execute(group, [READER, 1]),
        Ok(1),
        "a group numbered 1 is stored"
    );

    let mark = "INSERT INTO library_arrangement (user_id, revision, last_group_id)
                VALUES (?1, 1, ?2)";
    let refused = conn
        .execute(mark, [READER, -1])
        .expect_err("a mark of -1 was stored");
    assert!(
        refused.to_string().contains("CHECK constraint failed"),
        "a mark of -1 is refused by its CHECK: {refused}"
    );
    assert_eq!(
        conn.execute(mark, [READER, 0]),
        Ok(1),
        "a mark of 0 is stored"
    );
}

#[test]
fn saves_follow_the_contract() -> Result<(), String> {
    let contract = contract();
    let saves = &contract["saves"];
    let now = arrangement_of(&saves["current"]);
    let cases = saves["cases"].as_array().expect("the save cases");
    for case in cases {
        let label = &case["case"];
        let db = planted(&ids(&saves["visible"]), &saves["stored"]);
        assert_eq!(
            places_of(&db.conn(), 16),
            1,
            "{label}: hidden library 16 is placed before the save"
        );

        let answer = saved(&db, &save_of(&case["save"]));
        let expected = match case["code"].as_i64() {
            Some(200) => Ok(arrangement_of(&case["answer"])),
            Some(409) => Err(SaveError::Stale(now.clone())),
            Some(400) => Err(SaveError::Malformed(
                case["answer"]
                    .as_str()
                    .unwrap_or_else(|| panic!("a refusal's words: {case}"))
                    .to_owned(),
            )),
            code => panic!("no save code {code:?}: {label}"),
        };
        assert_eq!(answer, expected, "{label}");

        let conn = db.conn();
        if answer.is_ok() {
            assert_eq!(
                places_of(&conn, 16),
                0,
                "{label}: a hidden library's place goes at the next save"
            );
        } else {
            let access = account::access_for(&conn, READER)?;
            assert_eq!(
                current(&conn, &access, READER)?,
                now,
                "{label}: a refused save stores nothing"
            );
        }
    }
    Ok(())
}

/// A save holds at most the contract's limit of groups: the group past it is
/// refused and nothing is stored, and a save of the limit is accepted.
#[test]
fn a_save_holds_at_most_the_group_count_limit() -> Result<(), String> {
    let contract = contract();
    let saves = &contract["saves"];
    let rule = &saves["group_count"];
    let limit = rule["limit"]
        .as_u64()
        .and_then(|limit| usize::try_from(limit).ok())
        .expect("the group count limit");
    assert_eq!(
        limit, GROUP_COUNT_LIMIT,
        "the contract's limit is the store's"
    );
    let base = saves["stored"]["revision"]
        .as_i64()
        .expect("the stored revision");
    let groups = |count: usize| Save {
        base,
        items: (1..=count)
            .map(|name| Placed::Group {
                id: None,
                name: name.to_string(),
                libraries: Vec::new(),
            })
            .collect(),
    };
    let db = planted(&ids(&saves["visible"]), &saves["stored"]);

    assert_eq!(
        saved(&db, &groups(limit + 1)),
        Err(SaveError::Malformed(
            rule["answer"]
                .as_str()
                .expect("the refusal's words")
                .to_owned()
        ))
    );
    {
        let conn = db.conn();
        let access = account::access_for(&conn, READER)?;
        assert_eq!(
            current(&conn, &access, READER)?,
            arrangement_of(&saves["current"]),
            "a refused save stores nothing"
        );
    }
    let accepted = saved(&db, &groups(limit)).map_err(|e| format!("{e:?}"))?;
    let kept = accepted
        .items
        .iter()
        .filter(|item| matches!(item, Item::Group(_)))
        .count();
    assert_eq!((accepted.revision, kept), (base + 1, limit));
    Ok(())
}

/// The store deletes a library with its last directory (migration 19), so
/// this one is written back by hand with none, as browse's tests write one
/// (O205): granted and existing, but not listed.
#[test]
fn a_library_with_no_directory_is_left_out_and_refused() -> Result<(), String> {
    let contract = contract();
    let saves = &contract["saves"];
    let db = planted(&ids(&saves["visible"]), &saves["stored"]);
    db.conn()
        .execute_batch(
            "DELETE FROM root WHERE id = 114;
             INSERT INTO library (id, name) VALUES (14, 'Light Novels');
             INSERT INTO user_library (user_id, library_id) VALUES (7, 14);",
        )
        .expect("library 14 granted, with no directory");
    let listed = arrangement_of(&saves["current"]);
    let left = Arrangement {
        revision: listed.revision,
        items: listed
            .items
            .iter()
            .filter(|item| **item != Item::Library(14))
            .cloned()
            .collect(),
    };
    assert_eq!(
        left.items.len() + 1,
        listed.items.len(),
        "the contract lists library 14"
    );

    {
        let conn = db.conn();
        let access = account::access_for(&conn, READER)?;
        assert!(access.grants(14), "library 14 is still granted");
        assert_eq!(current(&conn, &access, READER)?, left);
    }
    assert_eq!(
        saved(
            &db,
            &Save {
                base: listed.revision,
                items: vec![Placed::Library(14)],
            }
        ),
        Err(SaveError::Stale(left))
    );
    Ok(())
}

/// **A group's id is never given again within its account**: not once its
/// group is deleted, and not after a save that leaves no group at all, since
/// clients key a group's collapse and its page's address by id. The other
/// account's group 9 moves none of the reader's ids, which start at 1.
#[test]
fn a_deleted_groups_id_is_not_given_again() -> Result<(), String> {
    let db = planted(&[11, 12], &Value::Null);
    let named = |id: Option<i64>, name: &str| Placed::Group {
        id,
        name: name.to_owned(),
        libraries: Vec::new(),
    };
    let ids_after = |base: i64, items: Vec<Placed>| -> Result<Vec<i64>, String> {
        let saved = saved(&db, &Save { base, items }).map_err(|e| format!("{e:?}"))?;
        Ok(saved
            .items
            .iter()
            .filter_map(|item| match item {
                Item::Group(group) => Some(group.id),
                Item::Library(_) => None,
            })
            .collect())
    };

    assert_eq!(
        ids_after(0, vec![named(None, "A"), named(None, "B")])?,
        [1, 2],
        "the reader's first two groups"
    );
    assert_eq!(
        ids_after(1, vec![named(Some(1), "A")])?,
        [1],
        "group 2 deleted"
    );
    assert_eq!(
        ids_after(2, vec![named(Some(1), "A"), named(None, "C")])?,
        [1, 3],
        "a new group after 2 was deleted"
    );
    assert_eq!(
        ids_after(3, vec![Placed::Library(11)])?,
        Vec::<i64>::new(),
        "every group deleted"
    );
    assert_eq!(
        ids_after(4, vec![named(None, "D")])?,
        [4],
        "a new group after a save with none"
    );
    Ok(())
}
