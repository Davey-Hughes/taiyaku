//! Account reading direction choices and per-writer retry state.

use rusqlite::{Connection, OptionalExtension as _, Transaction, params, types::Type};

use crate::{account::Access, browse};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Target {
    Global,
    Library(i64),
    Series(i64),
    Work(i64),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Direction {
    Rtl,
    Ltr,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Entry {
    pub target: Target,
    pub direction: Option<Direction>,
    pub revision: i64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Write {
    pub target: Target,
    pub direction: Option<Direction>,
    pub seed: bool,
    pub writer: String,
    pub sequence: i64,
}

/// Read this account's choices, including explicit clears.
///
/// # Errors
///
/// Returns a SQLite error if the choices cannot be read.
pub fn entries(conn: &Connection, user_id: i64) -> rusqlite::Result<Vec<Entry>> {
    let mut stmt = conn.prepare(
        "SELECT 0, NULL, direction, revision FROM reading_direction_global WHERE user_id = ?1
         UNION ALL
         SELECT 1, target_id, direction, revision FROM reading_direction_library WHERE user_id = ?1
         UNION ALL
         SELECT 2, target_id, direction, revision FROM reading_direction_series WHERE user_id = ?1
         UNION ALL
         SELECT 3, target_id, direction, revision FROM reading_direction_work WHERE user_id = ?1
         ORDER BY 1, 2",
    )?;
    stmt.query_map([user_id], |row| {
        let target = match row.get::<_, i64>(0)? {
            0 => Target::Global,
            1 => Target::Library(row.get(1)?),
            2 => Target::Series(row.get(1)?),
            3 => Target::Work(row.get(1)?),
            _ => unreachable!("target kind is a query literal"),
        };
        let direction = match row.get::<_, Option<String>>(2)?.as_deref() {
            None => None,
            Some("rtl") => Some(Direction::Rtl),
            Some("ltr") => Some(Direction::Ltr),
            Some(value) => {
                return Err(rusqlite::Error::FromSqlConversionFailure(
                    2,
                    Type::Text,
                    format!("invalid reading direction: {value}").into(),
                ));
            }
        };
        Ok(Entry {
            target,
            direction,
            revision: row.get(3)?,
        })
    })?
    .collect()
}

/// Whether `writer` may write for `user_id` where that account keeps `most`
/// writers: it is one of them, or there is room for it. Asked in the transaction
/// of the write, so that two new writers cannot both take the last place.
///
/// **A new writer is refused rather than an old one forgotten**: a writer's row
/// holds no time, so nothing here says which is the oldest, and a retry from one
/// that was forgotten would be applied a second time.
///
/// # Errors
///
/// Returns a SQLite error if the writers cannot be counted.
pub fn has_room_for(
    tx: &Transaction<'_>,
    user_id: i64,
    writer: &str,
    most: i64,
) -> rusqlite::Result<bool> {
    tx.query_row(
        "SELECT COUNT(*) < ?3 FROM reading_direction_writer
          WHERE user_id = ?1 AND writer <> ?2",
        params![user_id, writer, most],
        |row| row.get(0),
    )
}

/// Which way one account reads one book.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Resolved {
    pub direction: Direction,
    /// The series the book is filed in: what a flip in the reader writes to.
    pub series: Option<i64>,
}

/// Which way `user_id` reads the work at `slug`: `None` when no work has this
/// slug. `file_says` is the document's `work.reading`.
///
/// The first of these that says: the series' own choice, or the work's own
/// where it is in no series; the libraries that hold it; a file that itself
/// says left to right; the global choice; right to left. A file's right to
/// left does not count, since it is what every comic archive is read as.
///
/// # Errors
///
/// Returns an error if a query fails.
pub fn resolve(
    conn: &Connection,
    user_id: i64,
    access: &Access,
    slug: &str,
    file_says: Direction,
) -> Result<Option<Resolved>, String> {
    let Some((work, series)) = conn
        .query_row(
            "SELECT id, series_id FROM work WHERE slug = ?1",
            [slug],
            |row| Ok((row.get::<_, i64>(0)?, row.get::<_, Option<i64>>(1)?)),
        )
        .optional()
        .map_err(|e| format!("reading the series of work `{slug}`: {e}"))?
    else {
        return Ok(None);
    };
    let choices = entries(conn, user_id)
        .map_err(|e| format!("reading the direction choices of user {user_id}: {e}"))?;
    let chosen_for = |target: Target| {
        choices
            .iter()
            .find(|entry| entry.target == target)
            .and_then(|entry| entry.direction)
    };
    // A work's own choice from before it joined a series stays in the store.
    let target = series.map_or(Target::Work(work), Target::Series);
    let direction = if let Some(own) = chosen_for(target) {
        own
    } else if let Some(shared) = libraries_say(conn, access, &choices, target)? {
        shared
    } else if file_says == Direction::Ltr {
        Direction::Ltr
    } else {
        chosen_for(Target::Global).unwrap_or(Direction::Rtl)
    };
    Ok(Some(Resolved { direction, series }))
}

/// The direction chosen for the libraries that hold `target`, a series or a
/// work: `None` where none has a choice, or where two disagree. Only a library
/// `access` was granted counts.
fn libraries_say(
    conn: &Connection,
    access: &Access,
    choices: &[Entry],
    target: Target,
) -> Result<Option<Direction>, String> {
    let mut said = None;
    for choice in choices {
        let (Target::Library(library), Some(direction)) = (choice.target, choice.direction) else {
            continue;
        };
        if said == Some(direction) {
            continue;
        }
        let Some(scope) = browse::library_scope(conn, access, library)? else {
            continue;
        };
        let holds = match target {
            Target::Series(id) => browse::visible_series_exists(conn, &scope.access(), id),
            Target::Work(id) => browse::visible_standalone_slug(conn, &scope.access(), id)
                .map(|slug| slug.is_some()),
            Target::Global | Target::Library(_) => Ok(false),
        }
        .map_err(|e| format!("reading whether library {library} holds {target:?}: {e}"))?;
        if !holds {
            continue;
        }
        if said.is_some() {
            return Ok(None);
        }
        said = Some(direction);
    }
    Ok(said)
}

/// Apply a validated write in the caller's transaction. A duplicate or losing
/// seed is successful, but only the losing seed advances the writer.
///
/// # Errors
///
/// Returns a SQLite error if the write fails; the caller must roll back the
/// transaction so the writer's sequence and the choice stay in sync.
pub fn apply(tx: &Transaction<'_>, user_id: i64, write: &Write) -> rusqlite::Result<()> {
    let advanced = tx.execute(
        "INSERT INTO reading_direction_writer (user_id, writer, sequence) VALUES (?1, ?2, ?3)
         ON CONFLICT (user_id, writer) DO UPDATE SET sequence = excluded.sequence
         WHERE reading_direction_writer.sequence < excluded.sequence",
        params![user_id, write.writer, write.sequence],
    )?;
    if advanced == 0 {
        return Ok(());
    }

    let insert = match write.target {
        Target::Global => {
            "INSERT INTO reading_direction_global (user_id, direction, revision) VALUES (?1, ?2, 1)"
        }
        Target::Library(_) => {
            "INSERT INTO reading_direction_library (user_id, direction, revision, target_id)
             VALUES (?1, ?2, 1, ?3)"
        }
        Target::Series(_) => {
            "INSERT INTO reading_direction_series (user_id, direction, revision, target_id)
             VALUES (?1, ?2, 1, ?3)"
        }
        Target::Work(_) => {
            "INSERT INTO reading_direction_work (user_id, direction, revision, target_id)
             VALUES (?1, ?2, 1, ?3)"
        }
    };
    // A clear still occupies its key and must prevent any later seed.
    let on_conflict = if write.seed {
        "DO NOTHING"
    } else {
        "DO UPDATE SET direction = excluded.direction, revision = revision + 1"
    };
    let sql = format!("{insert} ON CONFLICT {on_conflict}");
    let direction = write.direction.map(|direction| match direction {
        Direction::Rtl => "rtl",
        Direction::Ltr => "ltr",
    });
    match write.target {
        Target::Global => tx.execute(&sql, params![user_id, direction])?,
        Target::Library(id) | Target::Series(id) | Target::Work(id) => {
            tx.execute(&sql, params![user_id, direction, id])?
        }
    };
    Ok(())
}

#[cfg(test)]
mod tests;
