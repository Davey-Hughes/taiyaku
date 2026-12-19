//! Each account's arrangement of the libraries it sees: named groups, and one
//! order for the groups and the libraries in no group
//! (`docs/superpowers/specs/2026-12-18-library-groups-design.md`).
//!
//! **What is stored is read against what the account sees now**, so a grant,
//! a revoke or a new library needs no write here: a library the account no
//! longer sees is left out wherever it was placed, and one it sees that no
//! place names comes last, in [`browse::status`]'s order.

use std::collections::{HashMap, HashSet};

use rusqlite::{Connection, OptionalExtension, Transaction, params};

use crate::account::Access;
use crate::browse::{self, LibraryEntry};
use crate::libraries::trim_name;

/// The most `char`s a group's name holds once trimmed.
pub const GROUP_NAME_LIMIT: usize = 100;

/// The most groups one save holds: far more than an arrangement made by hand
/// needs, and few enough that a save's write stays short under the store's
/// write lock, which every other writer waits on.
pub const GROUP_COUNT_LIMIT: usize = 1000;

/// One entry of an account's top level.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Item {
    Group(Group),
    Library(i64),
}

/// A named group, with the libraries in it in the account's order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Group {
    pub id: i64,
    pub name: String,
    pub libraries: Vec<i64>,
}

/// An account's arrangement as it reads now. Revision 0 is an account that
/// has never saved one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Arrangement {
    pub revision: i64,
    pub items: Vec<Item>,
}

/// One entry of a save's top level: a group the account has, named by its
/// id, or a new one with none; or a library in no group.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Placed {
    Group {
        id: Option<i64>,
        name: String,
        libraries: Vec<i64>,
    },
    Library(i64),
}

/// A whole arrangement to store, made from revision `base`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Save {
    pub base: i64,
    pub items: Vec<Placed>,
}

/// A [`Save`] that keeps its own rules, each group's name as it is stored:
/// what [`check`] answers and [`save`] stores.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Checked(Save);

/// Why [`save`] stored nothing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SaveError {
    /// The save was made from an older arrangement than this current one: its
    /// base is not the stored revision, or it places a library the account
    /// does not see.
    Stale(Arrangement),
    /// The caller's mistake, in the words the API answers with.
    Malformed(String),
    /// A store fault.
    Store(String),
}

/// [`browse::Status`] with its libraries in the account's order, and
/// the arrangement that order follows.
#[derive(Debug, Clone, PartialEq)]
pub struct ArrangedStatus {
    pub libraries: Vec<LibraryEntry>,
    pub arrangement: Arrangement,
    pub restricted: bool,
}

/// Account `user_id`'s arrangement of the libraries `access` lists.
///
/// # Errors
///
/// Returns an error if a query fails.
pub fn current(conn: &Connection, access: &Access, user_id: i64) -> Result<Arrangement, String> {
    read(conn, access, user_id).map(|(_, arrangement)| arrangement)
}

/// [`browse::status`] in account `user_id`'s order, each group's libraries in
/// the group's place, with the arrangement it follows.
///
/// # Errors
///
/// Returns an error if a query fails.
pub fn arranged_status(
    conn: &Connection,
    access: &Access,
    user_id: i64,
) -> Result<ArrangedStatus, String> {
    let (status, arrangement) = read(conn, access, user_id)?;
    let mut entries: HashMap<i64, LibraryEntry> = status
        .libraries
        .into_iter()
        .map(|entry| (entry.id, entry))
        .collect();
    let libraries = arrangement
        .items
        .iter()
        .flat_map(|item| match item {
            Item::Group(group) => group.libraries.as_slice(),
            Item::Library(id) => std::slice::from_ref(id),
        })
        .filter_map(|id| entries.remove(id))
        .collect();
    Ok(ArrangedStatus {
        libraries,
        arrangement,
        restricted: status.restricted,
    })
}

/// Store `save` as account `user_id`'s whole arrangement and answer it as it
/// now reads: the next revision, and the ids given to new groups. The caller
/// commits `tx`, or rolls it back on an error, and opens it IMMEDIATE, so a
/// racing save meets the new revision (a 409), not a lock it cannot upgrade.
///
/// Checked after [`check`], in the API's order: its base against the stored
/// revision, each group it names being the account's, and each library it
/// places being one `access` lists ([`browse::status`]).
///
/// # Errors
///
/// See [`SaveError`].
pub fn save(
    tx: &Transaction<'_>,
    access: &Access,
    user_id: i64,
    save: &Checked,
) -> Result<Arrangement, SaveError> {
    let Checked(Save { base, items }) = save;
    let (status, now) = read(tx, access, user_id).map_err(SaveError::Store)?;
    if *base != now.revision {
        return Err(SaveError::Stale(now));
    }
    // The arrangement as it reads lists every group the account has, its
    // libraries seen or not.
    let owned: HashSet<i64> = now
        .items
        .iter()
        .filter_map(|item| match item {
            Item::Group(group) => Some(group.id),
            Item::Library(_) => None,
        })
        .collect();
    let foreign = items.iter().find_map(|item| match item {
        Placed::Group { id: Some(id), .. } if !owned.contains(id) => Some(*id),
        _ => None,
    });
    if let Some(id) = foreign {
        return Err(SaveError::Malformed(format!("no group {id}")));
    }
    let shown: HashSet<i64> = status.libraries.iter().map(|entry| entry.id).collect();
    let hidden = items
        .iter()
        .flat_map(|item| match item {
            Placed::Group { libraries, .. } => libraries.as_slice(),
            Placed::Library(id) => std::slice::from_ref(id),
        })
        .any(|library| !shown.contains(library));
    if hidden {
        return Err(SaveError::Stale(now));
    }
    write(tx, user_id, items, base + 1)
        .map_err(|e| SaveError::Store(format!("saving account {user_id}'s arrangement: {e}")))?;
    current(tx, access, user_id).map_err(SaveError::Store)
}

/// `save` with each group's name as it is stored, or why it breaks a rule of
/// its own: more than [`GROUP_COUNT_LIMIT`] groups, a library placed twice, a
/// group listed twice, or a name empty, too long or an earlier group's in ASCII
/// case, as library names clash (migration 16). The first item that breaks a
/// rule answers. It reads no store, so a caller checks before taking the lock.
///
/// # Errors
///
/// The rule broken, in the words the API answers with.
pub fn check(save: &Save) -> Result<Checked, String> {
    let mut placed = HashSet::new();
    let mut place = |library: i64| {
        if placed.insert(library) {
            Ok(())
        } else {
            Err(format!("library {library} is placed more than once"))
        }
    };
    let mut groups = HashSet::new();
    let mut counted = 0_usize;
    // Each earlier name as stored, keyed as `eq_ignore_ascii_case` compares.
    let mut names: HashMap<String, &str> = HashMap::new();
    let mut items = Vec::with_capacity(save.items.len());
    for item in &save.items {
        match item {
            Placed::Library(library) => {
                place(*library)?;
                items.push(item.clone());
            }
            Placed::Group {
                id,
                name,
                libraries,
            } => {
                counted += 1;
                if counted > GROUP_COUNT_LIMIT {
                    return Err(format!(
                        "an arrangement holds at most {GROUP_COUNT_LIMIT} groups"
                    ));
                }
                if let Some(id) = *id
                    && !groups.insert(id)
                {
                    return Err(format!("group {id} is listed more than once"));
                }
                let name = trim_name(name);
                if name.is_empty() {
                    return Err("a group needs a name".to_owned());
                }
                if name.chars().count() > GROUP_NAME_LIMIT {
                    return Err(format!(
                        "a group name is at most {GROUP_NAME_LIMIT} characters"
                    ));
                }
                if let Some(earlier) = names.insert(name.to_ascii_lowercase(), name) {
                    return Err(format!("a group is already called `{earlier}`"));
                }
                for &library in libraries {
                    place(library)?;
                }
                items.push(Placed::Group {
                    id: *id,
                    name: name.to_owned(),
                    libraries: libraries.clone(),
                });
            }
        }
    }
    Ok(Checked(Save {
        base: save.base,
        items,
    }))
}

/// Replace account `user_id`'s groups and places with `items`, and store
/// `revision`.
///
/// **A new group takes the next id above the account's `last_group_id`**,
/// which is stored with the revision: ids are the account's own, and none it
/// gave out is given again, though the group holding it was deleted.
///
/// **Every group is deleted and inserted again**, a kept one under its own
/// id: `library_group_name_folded` is checked row by row, so two groups that
/// swap names, updated in place, would each meet the other's old name.
fn write(
    tx: &Transaction<'_>,
    user_id: i64,
    items: &[Placed],
    revision: i64,
) -> rusqlite::Result<()> {
    let mut last_group_id: i64 = tx
        .query_row(
            "SELECT last_group_id FROM library_arrangement WHERE user_id = ?1",
            [user_id],
            |row| row.get(0),
        )
        .optional()?
        .unwrap_or(0);
    tx.execute("DELETE FROM library_place WHERE user_id = ?1", [user_id])?;
    tx.execute("DELETE FROM library_group WHERE user_id = ?1", [user_id])?;
    let mut group = tx.prepare(
        "INSERT INTO library_group (user_id, id, name, position) VALUES (?1, ?2, ?3, ?4)",
    )?;
    let mut place = tx.prepare(
        "INSERT INTO library_place (user_id, library_id, group_id, position)
         VALUES (?1, ?2, ?3, ?4)",
    )?;
    for (position, item) in (0_i64..).zip(items) {
        match item {
            Placed::Group {
                id,
                name,
                libraries,
            } => {
                let id = id.unwrap_or_else(|| {
                    last_group_id += 1;
                    last_group_id
                });
                group.execute(params![user_id, id, name, position])?;
                for (inside, library) in (0_i64..).zip(libraries) {
                    place.execute(params![user_id, library, id, inside])?;
                }
            }
            Placed::Library(library) => {
                place.execute(params![user_id, library, None::<i64>, position])?;
            }
        }
    }
    tx.execute(
        "INSERT INTO library_arrangement (user_id, revision, last_group_id) VALUES (?1, ?2, ?3)
         ON CONFLICT (user_id) DO UPDATE
         SET revision = excluded.revision, last_group_id = excluded.last_group_id",
        params![user_id, revision, last_group_id],
    )?;
    Ok(())
}

/// Group `group`'s stored libraries in order, whether or not `owner` still
/// sees them; `None` unless `owner` has that group.
pub(crate) fn group_libraries(
    conn: &Connection,
    owner: i64,
    group: i64,
) -> Result<Option<Vec<i64>>, String> {
    let failed = |e: rusqlite::Error| format!("reading group {group}'s libraries: {e}");
    let mut statement = conn
        .prepare(
            "SELECT p.library_id FROM library_group g
               LEFT JOIN library_place p ON p.group_id = g.id AND p.user_id = g.user_id
              WHERE g.id = ?2 AND g.user_id = ?1
              ORDER BY p.position, p.library_id",
        )
        .map_err(failed)?;
    let rows = statement
        .query_map(params![owner, group], |row| row.get::<_, Option<i64>>(0))
        .map_err(failed)?
        .collect::<rusqlite::Result<Vec<_>>>()
        .map_err(failed)?;
    Ok((!rows.is_empty()).then(|| rows.into_iter().flatten().collect()))
}

/// Every library account `owner` placed in a group, by group, each group's
/// in order: one query, however many groups there are. A group with none has
/// no entry.
fn libraries_by_group(conn: &Connection, owner: i64) -> Result<HashMap<i64, Vec<i64>>, String> {
    let failed = |e: rusqlite::Error| format!("reading account {owner}'s groups: {e}");
    let mut statement = conn
        .prepare(
            "SELECT group_id, library_id FROM library_place
              WHERE user_id = ?1 AND group_id IS NOT NULL
              ORDER BY group_id, position, library_id",
        )
        .map_err(failed)?;
    let rows = statement
        .query_map([owner], |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?))
        })
        .map_err(failed)?;
    let mut grouped: HashMap<i64, Vec<i64>> = HashMap::new();
    for row in rows {
        let (group, library) = row.map_err(failed)?;
        grouped.entry(group).or_default().push(library);
    }
    Ok(grouped)
}

/// The stored arrangement read against `visible`, the libraries the account
/// sees in [`browse::status`]'s order.
fn arrange(
    conn: &Connection,
    user_id: i64,
    visible: &[LibraryEntry],
) -> Result<Arrangement, String> {
    let failed = |e: rusqlite::Error| format!("reading account {user_id}'s arrangement: {e}");
    let revision = conn
        .query_row(
            "SELECT revision FROM library_arrangement WHERE user_id = ?1",
            [user_id],
            |row| row.get(0),
        )
        .optional()
        .map_err(failed)?
        .unwrap_or(0);
    let mut statement = conn
        .prepare(
            "SELECT id, name, position FROM library_group WHERE user_id = ?1
             UNION ALL
             SELECT library_id, NULL, position FROM library_place
              WHERE user_id = ?1 AND group_id IS NULL
             ORDER BY position, id",
        )
        .map_err(failed)?;
    let top = statement
        .query_map([user_id], |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, Option<String>>(1)?))
        })
        .map_err(failed)?
        .collect::<rusqlite::Result<Vec<_>>>()
        .map_err(failed)?;

    let mut grouped = libraries_by_group(conn, user_id)?;

    let shown: HashSet<i64> = visible.iter().map(|entry| entry.id).collect();
    let mut placed = HashSet::new();
    let mut items = Vec::new();
    for (id, name) in top {
        match name {
            Some(name) => {
                let libraries: Vec<i64> = grouped
                    .remove(&id)
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|library| shown.contains(library))
                    .collect();
                placed.extend(libraries.iter().copied());
                items.push(Item::Group(Group {
                    id,
                    name,
                    libraries,
                }));
            }
            None if shown.contains(&id) => {
                placed.insert(id);
                items.push(Item::Library(id));
            }
            None => {}
        }
    }
    items.extend(
        visible
            .iter()
            .filter(|entry| !placed.contains(&entry.id))
            .map(|entry| Item::Library(entry.id)),
    );
    Ok(Arrangement { revision, items })
}

/// The libraries `access` lists and account `user_id`'s arrangement of them,
/// both read from one committed state.
fn read(
    conn: &Connection,
    access: &Access,
    user_id: i64,
) -> Result<(browse::Status, Arrangement), String> {
    let _snapshot = crate::one_snapshot(conn)
        .map_err(|e| format!("starting a read of the library arrangement: {e}"))?;
    let status = browse::status(conn, access)?;
    let arrangement = arrange(conn, user_id, &status.libraries)?;
    Ok((status, arrangement))
}

#[cfg(test)]
mod tests;
