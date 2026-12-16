use super::*;

#[test]
fn lru_evicts_least_recently_used_and_updates_on_get() {
    let mut cache = LruCache::new(2);
    cache.insert("a", 1);
    cache.insert("b", 2);
    assert_eq!(cache.len(), 2);
    assert_eq!(cache.get(&"a"), Some(&1));

    cache.insert("c", 3);
    assert_eq!(cache.len(), 2);
    assert_eq!(cache.get(&"b"), None);
    assert_eq!(cache.get(&"a"), Some(&1));
    assert_eq!(cache.get(&"c"), Some(&3));

    assert_eq!(cache.remove(&"a"), Some(1));
    assert_eq!(cache.len(), 1);
}

#[test]
fn overwriting_an_entry_makes_it_most_recently_used() {
    let mut cache = LruCache::new(2);
    cache.insert("a", 1);
    cache.insert("b", 2);
    cache.insert("a", 3);
    cache.insert("c", 4);

    assert_eq!(cache.get(&"b"), None);
    assert_eq!(cache.get(&"a"), Some(&3));
    assert_eq!(cache.len(), 2);
}

#[test]
fn a_spared_entry_is_neither_counted_nor_evicted_and_keeps_its_place() {
    let mut cache = LruCache::new(8);
    for (key, value) in [("k1", 10), ("k2", 20), ("k3", 30), ("k4", 40)] {
        cache.insert(key, value);
    }
    cache.evict_oldest_where(2, |v| *v == 10);
    assert_eq!(cache.len(), 3, "k1 is spared, and two of the rest are kept");

    // No longer spared, k1 is still the oldest, so it goes first.
    cache.evict_oldest_where(2, |_| false);
    assert_eq!(cache.get(&"k1"), None);
    assert_eq!(cache.get(&"k2"), None);
    assert_eq!(cache.get(&"k3"), Some(&30));
    assert_eq!(cache.get(&"k4"), Some(&40));
}

#[test]
fn get_or_insert_with_never_evicts_and_makes_the_entry_newest() {
    let mut cache = LruCache::new(2);
    cache.insert("a", 1);
    cache.insert("b", 2);
    assert_eq!(*cache.get_or_insert_with(&"c", || 3), 3);
    assert_eq!(cache.len(), 3, "a put past capacity evicts nothing");
    assert_eq!(
        *cache.get_or_insert_with(&"a", || 9),
        1,
        "an entry there is handed back, not made again"
    );

    cache.evict_oldest_where(2, |_| false);
    assert_eq!(cache.get(&"b"), None, "b is the oldest once a was used");
    assert_eq!(cache.get(&"a"), Some(&1));
    assert_eq!(cache.get(&"c"), Some(&3));
}

#[test]
fn evict_oldest_takes_the_least_recently_used_live_entry_and_peek_moves_nothing() {
    let mut cache = LruCache::new(8);
    for (key, value) in [("a", 1), ("b", 2), ("c", 3)] {
        cache.insert(key, value);
    }
    assert_eq!(cache.get(&"a"), Some(&1));
    assert_eq!(cache.peek(&"b"), Some(&2));
    assert_eq!(cache.remove(&"c"), Some(3));
    let mut values: Vec<i32> = cache.values().copied().collect();
    values.sort_unstable();
    assert_eq!(values, [1, 2]);

    assert!(
        cache.evict_oldest(),
        "b, peeked and not used, is the oldest"
    );
    assert_eq!(cache.peek(&"b"), None);
    assert!(cache.evict_oldest());
    assert_eq!(cache.len(), 0);
    assert!(!cache.evict_oldest(), "nothing is left to evict");
}

#[test]
fn touch_where_makes_an_entry_newest_only_where_it_holds() {
    let mut cache = LruCache::new(8);
    for (key, value) in [("a", 1), ("b", 2), ("c", 3)] {
        cache.insert(key, value);
    }
    assert!(!cache.touch_where(&"a", |v| *v == 9), "a is not 9, so left");
    assert!(!cache.touch_where(&"z", |_| true), "no entry, nothing made");
    assert_eq!(cache.len(), 3);
    cache.evict_oldest_where(2, |_| false);
    assert_eq!(cache.get(&"a"), None, "a stayed the oldest");

    assert!(cache.touch_where(&"b", |v| *v == 2));
    cache.evict_oldest_where(1, |_| false);
    assert_eq!(cache.get(&"c"), None, "c is older than b once b is touched");
    assert_eq!(cache.get(&"b"), Some(&2));
}
