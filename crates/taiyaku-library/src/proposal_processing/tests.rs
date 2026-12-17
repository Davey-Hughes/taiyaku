use super::{Batch, Outcome, finish, read, retry};
use rusqlite::Connection;

#[test]
fn failure_cutoff_survives_restart() {
    let dir = crate::tests::tempdir("proposal-processing-restart");
    let db = dir.path().join("library.sqlite");
    let conn = Connection::open(&db).expect("open database");
    crate::schema::migrate(&conn).expect("migrate");
    conn.execute("UPDATE proposal_processing SET requested = 2", [])
        .expect("seed two requested decisions");

    let first_failure = Batch {
        first: 1,
        through: 1,
        outcome: Outcome::DeriveFailed,
        messages: vec!["derive failed".into()],
    };
    finish(&conn, &first_failure).expect("record first failure");
    let state = read(&conn).expect("read after the earlier cutoff fails");
    assert_eq!((state.requested, state.completed), (2, 0));
    assert_eq!(state.failed_through, Some(1));
    assert!(state.requested > state.completed && state.failed_through != Some(state.requested));
    assert!(!retry(&conn, 1).expect("a superseded cutoff needs no retry"));

    let second_failure = Batch {
        first: 1,
        through: 2,
        outcome: Outcome::RefreshFailed,
        messages: vec!["refresh failed".into()],
    };
    finish(&conn, &second_failure).expect("record second failure");
    drop(conn);

    let conn = Connection::open(&db).expect("reopen database");
    let state = read(&conn).expect("read the paused queue");
    assert_eq!((state.requested, state.completed), (2, 0));
    assert_eq!(state.failed_through, Some(2));
    assert_eq!(state.latest.as_ref(), Some(&second_failure));
    assert_eq!(state.problem.as_ref(), Some(&second_failure));
    assert!(!retry(&conn, 1).expect("stale retry"));
    assert!(retry(&conn, 2).expect("retry the blocking cutoff"));
    assert!(!retry(&conn, 2).expect("duplicate retry"));
    assert_eq!(read(&conn).unwrap().failed_through, None);

    let warned = Batch {
        first: 1,
        through: 2,
        outcome: Outcome::Updated,
        messages: vec!["move refused".into()],
    };
    conn.execute("UPDATE proposal_processing SET requested = 3", [])
        .expect("request another decision while cutoff 2 is running");
    finish(&conn, &warned).expect("finish through cutoff 2 only");
    let state = read(&conn).unwrap();
    assert_eq!((state.requested, state.completed), (3, 2));
    assert_eq!(state.latest.as_ref(), Some(&warned));

    let clean = Batch {
        first: 3,
        through: 3,
        outcome: Outcome::Updated,
        messages: vec![],
    };
    finish(&conn, &clean).expect("finish the new cutoff");
    let state = read(&conn).unwrap();
    assert_eq!(state.completed, 3);
    assert_eq!(state.latest.as_ref(), Some(&clean));
    assert_eq!(state.problem.as_ref(), Some(&warned));
}

#[test]
fn outcome_uses_snake_case_wire_values() {
    for (outcome, wire) in [
        (Outcome::Updated, "updated"),
        (Outcome::DeriveFailed, "derive_failed"),
        (Outcome::RefreshFailed, "refresh_failed"),
    ] {
        assert_eq!(serde_json::to_value(outcome).unwrap(), wire);
    }
}
