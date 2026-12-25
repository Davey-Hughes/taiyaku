//! `GET /api/dictionary/{lang}/{word}` and `.../{lang}/at/{text}`: a word, or
//! the word a text begins with, looked up in the dictionary `taiyaku
//! dictionary import` built for its language, on this server, so a reader's
//! word never leaves it.

use std::sync::Arc;

use axum::{
    extract::{Path as AxPath, State},
    http::StatusCode,
    response::{IntoResponse, Response},
};

use crate::ServeState;

/// The language `lang` names, without its region, and where that language's
/// dictionary file is if this server has one, or the answer that says there
/// is none. Whether the file is there is [`open`]'s to find, on the blocking
/// pool: asked here it would read the disk on an async worker.
fn dictionary_for(
    state: &ServeState,
    lang: &str,
) -> Result<(String, std::path::PathBuf), Box<Response>> {
    // A book's language may carry a region, `ru-RU`; dictionaries are kept
    // by the language alone, and its name is a file's.
    let lang = lang
        .split(['-', '_'])
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    if !(2..=3).contains(&lang.len()) || !lang.bytes().all(|b| b.is_ascii_lowercase()) {
        return Err(Box::new(
            (
                StatusCode::BAD_REQUEST,
                format!("`{lang}` is no language code"),
            )
                .into_response(),
        ));
    }
    let path = state
        .dictionaries
        .as_ref()
        .map(|dir| dir.join(format!("{lang}.db")))
        .ok_or_else(|| Box::new(none_for(&lang)))?;
    Ok((lang, path))
}

/// 404 where this server has no dictionary for `lang`, which is how a reader
/// learns to say so.
fn none_for(lang: &str) -> Response {
    (
        StatusCode::NOT_FOUND,
        format!("this server has no dictionary for {lang}"),
    )
        .into_response()
}

fn entries_json(found: Vec<taiyaku_library::dictionary::Found>) -> Vec<serde_json::Value> {
    found
        .into_iter()
        .map(|f| {
            serde_json::json!({
                "word": f.word,
                "pos": f.pos,
                "glosses": f.glosses,
                "via": f.via,
            })
        })
        .collect()
}

fn unreadable(why: &str) -> Response {
    crate::routes::answered_and_logged(
        StatusCode::INTERNAL_SERVER_ERROR,
        "the dictionary could not be read",
        why,
    )
}

/// The dictionary at `path`, opened to read, or `None` where no file is
/// there: this server has none for that language.
fn open(path: &std::path::Path) -> Result<Option<rusqlite::Connection>, String> {
    if !path.is_file() {
        return Ok(None);
    }
    rusqlite::Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
        .map(Some)
        .map_err(|e| format!("{}: {e}", path.display()))
}

/// What the dictionary for `lang` has for `word`: each entry's headword,
/// part of speech and senses, and the form it was found by where that is not
/// the headword. 404 where this server has no dictionary for the language.
pub(crate) async fn lookup(
    State(state): State<Arc<ServeState>>,
    AxPath((lang, word)): AxPath<(String, String)>,
) -> Response {
    let (lang, path) = match dictionary_for(&state, &lang) {
        Ok(found) => found,
        Err(refused) => return *refused,
    };
    let korean = lang == "ko";
    let found = tokio::task::spawn_blocking(move || {
        let Some(conn) = open(&path)? else {
            return Ok(None);
        };
        // Korean writes its particles onto the word, so it alone is read
        // with them taken off.
        let found = if korean {
            taiyaku_library::dictionary::lookup_korean(&conn, &word)
        } else {
            taiyaku_library::dictionary::lookup(&conn, &word)
        };
        found.map(Some)
    })
    .await;
    match found {
        Ok(Ok(Some(found))) => axum::Json(entries_json(found)).into_response(),
        Ok(Ok(None)) => none_for(&lang),
        Ok(Err(why)) => unreadable(&why),
        Err(why) => unreadable(&why.to_string()),
    }
}

/// The longest word `text` begins with in the dictionary for `lang`, for a
/// tap on a book: `{"length", "entries"}`, the length in UTF-16 units because
/// the reader's offsets are. 400 where `text` is over `LONGEST_PREFIX` code
/// points, the most a word is tried at.
pub(crate) async fn lookup_at(
    State(state): State<Arc<ServeState>>,
    AxPath((lang, text)): AxPath<(String, String)>,
) -> Response {
    /// What a tap came to.
    enum At {
        /// This server has no dictionary for the language.
        NoDictionary,
        /// The text is over `LONGEST_PREFIX` code points.
        TooLong,
        Found(usize, Vec<taiyaku_library::dictionary::Found>),
    }

    let (lang, path) = match dictionary_for(&state, &lang) {
        Ok(found) => found,
        Err(refused) => return *refused,
    };
    let most = taiyaku_library::dictionary::LONGEST_PREFIX;
    let found = tokio::task::spawn_blocking(move || {
        // The file first: a language with no dictionary here is not found,
        // whatever was asked of it.
        let Some(conn) = open(&path)? else {
            return Ok(At::NoDictionary);
        };
        if text.chars().count() > most {
            return Ok(At::TooLong);
        }
        let (chars, found) = taiyaku_library::dictionary::longest_at(&conn, &text)?;
        let units: usize = text.chars().take(chars).map(char::len_utf16).sum();
        Ok::<_, String>(At::Found(units, found))
    })
    .await;
    match found {
        Ok(Ok(At::Found(length, found))) => {
            axum::Json(serde_json::json!({"length": length, "entries": entries_json(found)}))
                .into_response()
        }
        Ok(Ok(At::NoDictionary)) => none_for(&lang),
        Ok(Ok(At::TooLong)) => (
            StatusCode::BAD_REQUEST,
            format!("text is at most {most} code points"),
        )
            .into_response(),
        Ok(Err(why)) => unreadable(&why),
        Err(why) => unreadable(&why.to_string()),
    }
}

#[cfg(test)]
mod tests;
