use super::{Knew, KnewClear, SaveId, Verdict, judge, judge_unlisted};
use crate::{EndObservation, Position};
use serde::Deserialize;

const CONTRACT: &str = include_str!("../../../../docs/contracts/position-saves.json");

#[derive(Deserialize)]
struct Contract {
    server: Vec<Case>,
}

#[derive(Deserialize)]
struct Case {
    name: String,
    stored: Vec<Stored>,
    cleared: Option<String>,
    overtaken: bool,
    put: Put,
    verdict: String,
}

#[derive(Deserialize)]
struct Stored {
    edition: String,
    save: String,
    finished: bool,
}

fn deserialize_knew_clear<'de, D>(deserializer: D) -> Result<Option<KnewClear>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Option::<SaveId>::deserialize(deserializer)
        .map(|clear| Some(clear.map_or(KnewClear::None, KnewClear::Known)))
}

// A misspelt `knew` or `knew_clear` would be read as a save without one.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Put {
    edition: String,
    save: SaveId,
    knew: Option<Knew>,
    #[serde(default, deserialize_with = "deserialize_knew_clear")]
    knew_clear: Option<KnewClear>,
}

fn position(edition: &str, save: Option<&str>, finished: bool) -> Position {
    Position {
        edition: edition.into(),
        slot: 1,
        updated: "2026-12-16 09:00:00".into(),
        at: None,
        save: save.map(Into::into),
        end: finished.then(|| EndObservation::Epub {
            revision: "epub-v1:abc:12".into(),
        }),
    }
}

fn knew(json: &str) -> Knew {
    serde_json::from_str(json).expect("a valid knew")
}

#[test]
fn every_contract_case_is_judged_as_written() {
    let contract: Contract = serde_json::from_str(CONTRACT).expect("the contract parses");
    assert!(!contract.server.is_empty(), "the contract holds no cases");
    for case in &contract.server {
        let stored: Vec<Position> = case
            .stored
            .iter()
            .map(|s| position(&s.edition, Some(&s.save), s.finished))
            .collect();
        let (edition, save) = (&case.put.edition, Some(&case.put.save));
        let cleared = case.cleared.as_deref();
        let knew_clear = case.put.knew_clear.as_ref();
        let verdict = match &case.put.knew {
            Some(knew) => judge(
                &stored,
                cleared,
                edition,
                save,
                knew,
                knew_clear,
                case.overtaken,
            ),
            None => judge_unlisted(&stored, cleared, edition, save, knew_clear, case.overtaken),
        };
        let expected = match case.verdict.as_str() {
            "landed" => Verdict::Landed,
            "write" => Verdict::Write,
            "refuse" => Verdict::Refuse,
            other => panic!("case {:?} names the verdict {other:?}", case.name),
        };
        assert_eq!(verdict, expected, "case {:?}", case.name);
    }
}

#[test]
fn a_position_without_an_id_counts_as_known() {
    let stored = [position("en", None, false)];
    let save = SaveId::try_from("p1".to_string()).unwrap();
    assert_eq!(
        judge(&stored, None, "en", Some(&save), &knew("{}"), None, false),
        Verdict::Write
    );
}

#[test]
fn an_id_outside_the_limits_is_refused() {
    let longest = "a".repeat(64);
    assert!(serde_json::from_str::<SaveId>(&format!("\"{longest}\"")).is_ok());
    assert!(serde_json::from_str::<SaveId>("\"A-z_09\"").is_ok());
    for bad in ["".to_string(), "a".repeat(65), "a b".into(), "é".into()] {
        let quoted = serde_json::to_string(&bad).unwrap();
        assert!(serde_json::from_str::<SaveId>(&quoted).is_err(), "{bad:?}");
        assert!(
            serde_json::from_str::<Knew>(&format!("{{\"en\": [{quoted}]}}")).is_err(),
            "{bad:?} inside knew"
        );
    }
    assert!(serde_json::from_str::<Knew>(&format!("{{\"en\": [\"{longest}\"]}}")).is_ok());
}

#[test]
fn more_than_64_known_ids_are_refused() {
    let ids = |range: std::ops::Range<u32>| -> String {
        range
            .map(|n| format!("\"i{n}\""))
            .collect::<Vec<_>>()
            .join(",")
    };
    let over = |total: u32| {
        format!(
            "{{\"en\": [{}], \"raw\": [{}]}}",
            ids(0..32),
            ids(32..total)
        )
    };
    assert!(serde_json::from_str::<Knew>(&over(64)).is_ok());
    assert!(serde_json::from_str::<Knew>(&over(65)).is_err());
    // Repeats count as sent.
    let repeated = format!("{{\"en\": [{}]}}", vec!["\"w1\""; 65].join(","));
    assert!(serde_json::from_str::<Knew>(&repeated).is_err());
}

#[test]
fn a_save_without_an_id_is_never_landed() {
    let known = knew(r#"{"en": ["w1"]}"#);
    for stored in [
        position("en", None, false),
        position("en", Some("w1"), false),
    ] {
        assert_eq!(
            judge(&[stored], None, "en", None, &known, None, false),
            Verdict::Write
        );
    }
}

#[test]
fn knew_clear_preserves_omitted_null_and_id_and_rejects_invalid_values() {
    let omitted: Put = serde_json::from_str(r#"{"edition":"en","save":"p1","knew":{}}"#).unwrap();
    assert_eq!(omitted.knew_clear, None);

    let null_clear: Put =
        serde_json::from_str(r#"{"edition":"en","save":"p1","knew":{},"knew_clear":null}"#)
            .unwrap();
    assert_eq!(null_clear.knew_clear, Some(KnewClear::None));

    let with_clear: Put =
        serde_json::from_str(r#"{"edition":"en","save":"p1","knew":{},"knew_clear":"c1"}"#)
            .unwrap();
    assert_eq!(
        with_clear.knew_clear,
        Some(KnewClear::Known(
            SaveId::try_from("c1".to_string()).unwrap()
        ))
    );

    for bad in [r#""""#, r#""a b""#, "123", "true"] {
        let json = format!(r#"{{"edition":"en","save":"p1","knew":{{}},"knew_clear":{bad}}}"#);
        assert!(serde_json::from_str::<Put>(&json).is_err(), "{bad}");
    }
}
