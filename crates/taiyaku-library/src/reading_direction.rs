//! Account reading direction choices and per-writer retry state.

use rusqlite::{Connection, Transaction, params, types::Type};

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
