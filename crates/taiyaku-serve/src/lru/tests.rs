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
