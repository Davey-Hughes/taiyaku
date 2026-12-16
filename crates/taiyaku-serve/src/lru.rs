//! Bounded least-recently-used cache with zero `unsafe` code.

use std::collections::{HashMap, VecDeque};
use std::hash::Hash;

/// Bounded LRU cache backed by a `HashMap` and a lazy-compacted access queue.
#[derive(Debug)]
pub(crate) struct LruCache<K, V> {
    capacity: usize,
    clock: u64,
    map: HashMap<K, (V, u64)>,
    order: VecDeque<(K, u64)>,
}

impl<K, V> LruCache<K, V>
where
    K: Eq + Hash + Clone,
{
    pub(crate) fn new(capacity: usize) -> Self {
        Self {
            capacity: capacity.max(1),
            clock: 0,
            map: HashMap::new(),
            order: VecDeque::new(),
        }
    }

    pub(crate) fn get(&mut self, key: &K) -> Option<&V> {
        let tick = self.next_tick();
        if let Some((_, stamp)) = self.map.get_mut(key) {
            *stamp = tick;
            self.order.push_back((key.clone(), tick));
            self.compact_if_needed();
            return self.map.get(key).map(|(v, _)| v);
        }
        None
    }

    /// The entry at `key`, made by `make` where there is none, and made the
    /// newest either way. Never evicts, so a cache of slots filled after they
    /// are put, which a request waits on, evicts with
    /// [`Self::evict_oldest_where`] once one is filled.
    pub(crate) fn get_or_insert_with(&mut self, key: &K, make: impl FnOnce() -> V) -> &V {
        let tick = self.next_tick();
        self.map
            .entry(key.clone())
            .and_modify(|(_, stamp)| *stamp = tick)
            .or_insert_with(|| (make(), tick));
        self.order.push_back((key.clone(), tick));
        self.compact_if_needed();
        &self.map[key].0
    }

    pub(crate) fn insert(&mut self, key: K, value: V) {
        let tick = self.next_tick();
        self.map.insert(key.clone(), (value, tick));
        self.order.push_back((key, tick));
        self.evict_overflow();
        self.compact_if_needed();
    }

    /// Makes the entry at `key` the newest where `is` holds of it, and says
    /// whether it did. Evicts nothing, and leaves an entry `is` refuses, as
    /// one put since under the same key, where it stood.
    pub(crate) fn touch_where(&mut self, key: &K, is: impl FnOnce(&V) -> bool) -> bool {
        if !self.map.get(key).is_some_and(|(v, _)| is(v)) {
            return false;
        }
        let tick = self.next_tick();
        if let Some((_, stamp)) = self.map.get_mut(key) {
            *stamp = tick;
        }
        self.order.push_back((key.clone(), tick));
        self.compact_if_needed();
        true
    }

    pub(crate) fn remove(&mut self, key: &K) -> Option<V> {
        self.map.remove(key).map(|(v, _)| v)
    }

    /// The entry at `key`, left where it is in the order.
    pub(crate) fn peek(&self, key: &K) -> Option<&V> {
        self.map.get(key).map(|(v, _)| v)
    }

    /// Every entry, in no order.
    pub(crate) fn values(&self) -> impl Iterator<Item = &V> {
        self.map.values().map(|(v, _)| v)
    }

    /// Entries used more recently than `key`, or none if `key` is absent.
    pub(crate) fn newer_values(&self, key: &K) -> impl Iterator<Item = &V> {
        let stamp = self.map.get(key).map(|(_, stamp)| *stamp);
        self.order
            .iter()
            .rev()
            .take_while(move |(_, tick)| stamp.is_some_and(|stamp| stamp != *tick))
            .filter_map(|(key, tick)| {
                let (value, current) = self.map.get(key)?;
                (tick == current).then_some(value)
            })
    }

    /// Evicts the least recently used entry, `false` where there is none.
    pub(crate) fn evict_oldest(&mut self) -> bool {
        while let Some((oldest, oldest_tick)) = self.order.pop_front() {
            if self
                .map
                .get(&oldest)
                .is_some_and(|(_, cur)| *cur == oldest_tick)
            {
                self.map.remove(&oldest);
                return true;
            }
        }
        false
    }

    #[cfg_attr(not(test), allow(dead_code))]
    pub(crate) fn len(&self) -> usize {
        self.map.len()
    }

    /// Evicts the oldest entries until no more than `max_kept` are left that
    /// `spare` does not spare. A spared entry is neither counted nor evicted:
    /// a singleflight cache spares a slot still filling, so a request for it
    /// waits on that fill rather than starting the work again, and a slot
    /// that holds no answer takes up none of the room kept for answers.
    pub(crate) fn evict_oldest_where(
        &mut self,
        max_kept: usize,
        mut spare: impl FnMut(&V) -> bool,
    ) {
        let mut counted = self.map.values().filter(|(v, _)| !spare(v)).count();
        let mut spared = Vec::new();
        while counted > max_kept {
            let Some((oldest, oldest_tick)) = self.order.pop_front() else {
                break;
            };
            match self.map.get(&oldest) {
                Some((v, tick)) if *tick == oldest_tick => {
                    if spare(v) {
                        spared.push((oldest, oldest_tick));
                    } else {
                        self.map.remove(&oldest);
                        counted -= 1;
                    }
                }
                // A use since, queued further back, or an entry gone.
                _ => {}
            }
        }
        // Back at the front, oldest first: sparing an entry does not make it
        // newer than the entries used after it.
        for entry in spared.into_iter().rev() {
            self.order.push_front(entry);
        }
        self.compact_if_needed();
    }

    fn next_tick(&mut self) -> u64 {
        self.clock = self.clock.wrapping_add(1);
        self.clock
    }

    fn evict_overflow(&mut self) {
        while self.map.len() > self.capacity && self.evict_oldest() {}
    }

    fn compact_if_needed(&mut self) {
        if self.order.len() > self.capacity.saturating_mul(4).max(32) {
            let map = &self.map;
            self.order
                .retain(|(k, t)| map.get(k).is_some_and(|(_, cur)| cur == t));
        }
    }
}

#[cfg(test)]
mod tests;
