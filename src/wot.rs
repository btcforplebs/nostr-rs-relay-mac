//! Web-of-trust write gate.
//!
//! Only keys within `hops` follow-hops of a root pubkey may publish the gated
//! kinds (by default notes, reposts, reactions and comments). Every other kind
//! (DMs, app data, deletions, profiles) stays open to everyone.
//!
//! The trusted set is built from kind-3 contact lists fetched from seed relays,
//! refreshed on a timer, and cached on disk so a restart (or a seed relay being
//! down) doesn't open the gate. With no set at all — first start, nothing
//! cached, every seed unreachable — the gate fails OPEN and logs it: the relay
//! then behaves exactly as it did before the gate existed (keyword block and
//! dedup still apply), rather than refusing every note.

use crate::config::WotSettings;
use crate::event::Event;
use futures::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::RwLock;
use std::time::Duration;
use tokio_tungstenite::tungstenite::Message;
use tracing::{info, warn};

/// Authors per REQ when fetching hop-1 contact lists.
const AUTHORS_PER_REQ: usize = 250;
/// Per-REQ wait for EOSE.
const REQ_TIMEOUT: Duration = Duration::from_secs(30);
/// A refresh that comes back with fewer than this fraction of the previous set
/// is treated as a partial fetch and discarded.
const MIN_KEEP_RATIO: f64 = 0.5;
/// For 2 hops, at least this fraction of hop-1 keys must have had their
/// contact list found. Judged on every refresh, including the first one, so a
/// cold start whose hop-1 fetches timed out can't install (and cache) a
/// hop-1-only set. Measured on prod 2026-12-08: 816 of 1,065 (77%).
const MIN_HOP1_COVERAGE: f64 = 0.5;
/// Retry interval while no set is loaded (gate failing open).
const RETRY_WITHOUT_SET: Duration = Duration::from_secs(300);

static TRUSTED: RwLock<Option<HashSet<String>>> = RwLock::new(None);

/// What the gate says about one event.
#[derive(Debug, PartialEq, Eq)]
pub enum Verdict {
    /// Kind isn't gated, or the author is trusted.
    Allow,
    /// Gated kind, author outside the web of trust.
    Deny,
    /// Gated kind, but no trusted set is loaded yet (fail open).
    NoSet,
}

/// Pure decision, separated from the global so it can be tested.
pub fn decide(settings: &WotSettings, set: Option<&HashSet<String>>, event: &Event) -> Verdict {
    if !settings.kinds.contains(&event.kind) {
        return Verdict::Allow;
    }
    match set {
        None => Verdict::NoSet,
        Some(s) if s.contains(&event.pubkey) => Verdict::Allow,
        Some(_) => Verdict::Deny,
    }
}

/// Decision against the currently loaded set.
pub fn check(settings: &WotSettings, event: &Event) -> Verdict {
    let guard = TRUSTED.read().unwrap_or_else(|e| e.into_inner());
    decide(settings, guard.as_ref(), event)
}

fn install(set: HashSet<String>) {
    *TRUSTED.write().unwrap_or_else(|e| e.into_inner()) = Some(set);
}

fn current_len() -> usize {
    TRUSTED
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .as_ref()
        .map_or(0, |s| s.len())
}

fn is_hex_key(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

/// p-tags of a contact list that look like pubkeys.
fn follows_of(ev: &Event) -> impl Iterator<Item = &String> {
    ev.tags
        .iter()
        .filter(|t| t.len() >= 2 && t[0] == "p" && is_hex_key(&t[1]))
        .map(|t| &t[1])
}

/// Build the trusted set from the root's list and (for 2 hops) its follows'
/// lists. Always contains the root itself.
pub fn build_set(root: &str, hops: u8, lists: &HashMap<String, Event>) -> Option<HashSet<String>> {
    let root_list = lists.get(root)?;
    let mut set: HashSet<String> = follows_of(root_list).cloned().collect();
    if hops >= 2 {
        let hop1: Vec<String> = set.iter().cloned().collect();
        for k in hop1 {
            if let Some(l) = lists.get(&k) {
                set.extend(follows_of(l).cloned());
            }
        }
    }
    set.insert(root.to_owned());
    Some(set)
}

/// Keep only the newest valid kind-3 per author.
fn keep_newest(lists: &mut HashMap<String, Event>, ev: Event) {
    if ev.kind != 3 || ev.validate().is_err() {
        return;
    }
    match lists.get(&ev.pubkey) {
        Some(old) if old.created_at >= ev.created_at => {}
        _ => {
            lists.insert(ev.pubkey.clone(), ev);
        }
    }
}

/// Send one REQ and collect events until EOSE/CLOSED or timeout.
async fn req<S>(ws: &mut S, sub: &str, filter: Value) -> Vec<Event>
where
    S: futures::Stream<Item = Result<Message, tokio_tungstenite::tungstenite::Error>>
        + futures::Sink<Message>
        + Unpin,
{
    let mut out = vec![];
    if ws
        .send(Message::Text(json!(["REQ", sub, filter]).to_string()))
        .await
        .is_err()
    {
        return out;
    }
    let collect = async {
        while let Some(Ok(msg)) = ws.next().await {
            let Message::Text(txt) = msg else { continue };
            let Ok(Value::Array(arr)) = serde_json::from_str::<Value>(&txt) else { continue };
            match (arr.first().and_then(Value::as_str), arr.get(1).and_then(Value::as_str)) {
                (Some("EVENT"), Some(s)) if s == sub => {
                    if let Some(ev) = arr.get(2).and_then(|v| serde_json::from_value::<Event>(v.clone()).ok()) {
                        out.push(ev);
                    }
                }
                (Some("EOSE"), Some(s)) | (Some("CLOSED"), Some(s)) if s == sub => break,
                _ => {}
            }
        }
    };
    let _ = tokio::time::timeout(REQ_TIMEOUT, collect).await;
    let _ = ws.send(Message::Text(json!(["CLOSE", sub]).to_string())).await;
    out
}

/// Fetch the root's list, then (2 hops) its follows' lists, from one relay.
async fn fetch_from(url: &str, root: &str, hops: u8, lists: &mut HashMap<String, Event>) {
    let conn = tokio::time::timeout(REQ_TIMEOUT, tokio_tungstenite::connect_async(url)).await;
    let mut ws = match conn {
        Ok(Ok((ws, _))) => ws,
        Ok(Err(e)) => {
            warn!("wot: can't reach {}: {}", url, e);
            return;
        }
        Err(_) => {
            warn!("wot: timed out connecting to {}", url);
            return;
        }
    };
    for ev in req(&mut ws, "wot-root", json!({"kinds": [3], "authors": [root]})).await {
        keep_newest(lists, ev);
    }
    if hops >= 2 {
        // Use the newest root list seen so far (possibly from another seed).
        let hop1: Vec<String> = lists
            .get(root)
            .map(|l| follows_of(l).cloned().collect())
            .unwrap_or_default();
        for (i, chunk) in hop1.chunks(AUTHORS_PER_REQ).enumerate() {
            let sub = format!("wot-{}", i);
            for ev in req(&mut ws, &sub, json!({"kinds": [3], "authors": chunk})).await {
                keep_newest(lists, ev);
            }
        }
    }
    let _ = ws.close(None).await;
}

fn cache_path(data_dir: &str) -> PathBuf {
    Path::new(data_dir).join("wot-cache.json")
}

fn load_cache(path: &Path, root: &str, hops: u8) -> Option<HashSet<String>> {
    let v: Value = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
    // A cache built for another root or hop count doesn't apply.
    if v.get("root")?.as_str()? != root || v.get("hops")?.as_u64()? != u64::from(hops) {
        return None;
    }
    let keys = v.get("keys")?.as_array()?;
    Some(keys.iter().filter_map(|k| k.as_str().map(str::to_owned)).collect())
}

fn save_cache(path: &Path, root: &str, hops: u8, set: &HashSet<String>) {
    let body = json!({"root": root, "hops": hops, "keys": set.iter().collect::<Vec<_>>()});
    let tmp = path.with_extension("json.tmp");
    let ok = std::fs::write(&tmp, body.to_string()).and_then(|_| std::fs::rename(&tmp, path));
    if let Err(e) = ok {
        warn!("wot: couldn't write cache {}: {}", path.display(), e);
    }
}

/// How many hop-1 keys (the root's follows) had a contact list fetched.
pub fn hop1_coverage(root: &str, lists: &HashMap<String, Event>) -> (usize, usize) {
    let Some(root_list) = lists.get(root) else { return (0, 0) };
    let hop1: HashSet<&String> = follows_of(root_list).collect();
    let found = hop1.iter().filter(|k| lists.contains_key(k.as_str())).count();
    (found, hop1.len())
}

/// Whether a freshly built set should replace the current one.
/// `hop1` = (lists found, hop-1 size); only consulted for 2 hops.
pub fn accept_refresh(hops: u8, hop1: (usize, usize), new_len: usize, old_len: usize) -> bool {
    let (found, total) = hop1;
    if hops >= 2 && total > 0 && (found as f64) < (total as f64) * MIN_HOP1_COVERAGE {
        return false;
    }
    old_len == 0 || (new_len as f64) >= (old_len as f64) * MIN_KEEP_RATIO
}

async fn refresh_once(settings: &WotSettings, cache: &Path) {
    let root = settings.root.to_lowercase();
    let mut lists = HashMap::new();
    for url in &settings.seed_relays {
        fetch_from(url, &root, settings.hops, &mut lists).await;
    }
    let Some(set) = build_set(&root, settings.hops, &lists) else {
        warn!("wot: no contact list found for root on any seed relay; keeping the current set ({} keys)", current_len());
        return;
    };
    let old = current_len();
    let cov = hop1_coverage(&root, &lists);
    if !accept_refresh(settings.hops, cov, set.len(), old) {
        warn!(
            "wot: partial fetch ({} keys vs {} before; {}/{} follow lists found); keeping the current set",
            set.len(), old, cov.0, cov.1
        );
        return;
    }
    info!("wot: trusted set refreshed: {} keys ({} lists, was {})", set.len(), lists.len(), old);
    save_cache(cache, &root, settings.hops, &set);
    install(set);
}

/// Load the disk cache, then refresh on a timer. Call once at startup.
pub fn spawn(settings: WotSettings, data_dir: String) {
    let root = settings.root.to_lowercase();
    if !is_hex_key(&root) {
        warn!("wot: root {:?} is not a hex pubkey; gate disabled (fail open)", settings.root);
        return;
    }
    let cache = cache_path(&data_dir);
    match load_cache(&cache, &root, settings.hops) {
        Some(set) => {
            info!("wot: loaded {} trusted keys from cache", set.len());
            install(set);
        }
        None => warn!("wot: no usable cache; gated kinds stay open until the first refresh succeeds"),
    }
    tokio::spawn(async move {
        let every = Duration::from_secs(settings.refresh_seconds.max(300));
        loop {
            refresh_once(&settings, &cache).await;
            let wait = if current_len() == 0 { RETRY_WITHOUT_SET.min(every) } else { every };
            tokio::time::sleep(wait).await;
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ev(pubkey: &str, kind: u64, follows: &[&str]) -> Event {
        Event {
            id: String::new(),
            pubkey: pubkey.to_owned(),
            delegated_by: None,
            created_at: 1,
            kind,
            tags: follows.iter().map(|f| vec!["p".to_owned(), (*f).to_owned()]).collect(),
            content: String::new(),
            sig: String::new(),
            tagidx: None,
        }
    }

    fn key(c: char) -> String {
        std::iter::repeat(c).take(64).collect()
    }

    fn settings() -> WotSettings {
        WotSettings {
            enabled: true,
            root: key('a'),
            hops: 2,
            kinds: vec![1, 6, 7, 1111],
            seed_relays: vec![],
            refresh_seconds: 3600,
        }
    }

    #[test]
    fn two_hops_includes_friends_of_friends_only() {
        let (a, b, c, d) = (key('a'), key('b'), key('c'), key('d'));
        let mut lists = HashMap::new();
        lists.insert(a.clone(), ev(&a, 3, &[&b]));
        lists.insert(b.clone(), ev(&b, 3, &[&c]));
        lists.insert(c.clone(), ev(&c, 3, &[&d])); // 3 hops: not trusted
        let two = build_set(&a, 2, &lists).unwrap();
        assert!(two.contains(&a) && two.contains(&b) && two.contains(&c));
        assert!(!two.contains(&d));
        let one = build_set(&a, 1, &lists).unwrap();
        assert!(one.contains(&b) && !one.contains(&c));
    }

    #[test]
    fn no_root_list_means_no_set() {
        assert!(build_set(&key('a'), 2, &HashMap::new()).is_none());
    }

    #[test]
    fn junk_p_tags_are_ignored() {
        let a = key('a');
        let mut lists = HashMap::new();
        lists.insert(a.clone(), ev(&a, 3, &["npub1xyz", &key('B'), ""]));
        assert_eq!(build_set(&a, 2, &lists).unwrap().len(), 1);
    }

    #[test]
    fn gate_only_touches_gated_kinds() {
        let s = settings();
        let set: HashSet<String> = [key('a')].into_iter().collect();
        let stranger = key('e');
        for k in [1, 6, 7, 1111] {
            assert_eq!(decide(&s, Some(&set), &ev(&stranger, k, &[])), Verdict::Deny);
            assert_eq!(decide(&s, Some(&set), &ev(&key('a'), k, &[])), Verdict::Allow);
        }
        // DMs, Loge Hub app data + RPC, deletions, profiles stay open.
        for k in [0, 3, 5, 1059, 30078, 24135, 24150, 24167] {
            assert_eq!(decide(&s, Some(&set), &ev(&stranger, k, &[])), Verdict::Allow);
        }
        assert_eq!(decide(&s, None, &ev(&stranger, 1, &[])), Verdict::NoSet);
    }

    #[test]
    fn partial_refresh_is_rejected() {
        let good = (816, 1065);
        assert!(accept_refresh(2, good, 44_000, 0));
        assert!(accept_refresh(2, good, 30_000, 44_000));
        assert!(!accept_refresh(2, good, 1_000, 44_000));
        // Cold start whose hop-1 fetches timed out: refused, not cached.
        assert!(!accept_refresh(2, (40, 1065), 1_100, 0));
        // 1 hop doesn't need follow lists.
        assert!(accept_refresh(1, (0, 1065), 1_066, 0));
        // Root follows nobody: nothing to cover.
        assert!(accept_refresh(2, (0, 0), 1, 0));
    }

    #[test]
    fn coverage_counts_found_follow_lists() {
        let (a, b, c) = (key('a'), key('b'), key('c'));
        let mut lists = HashMap::new();
        lists.insert(a.clone(), ev(&a, 3, &[&b, &c]));
        lists.insert(b.clone(), ev(&b, 3, &[]));
        assert_eq!(hop1_coverage(&a, &lists), (1, 2));
        assert_eq!(hop1_coverage(&key('d'), &lists), (0, 0));
    }

    #[test]
    fn cache_round_trips_and_checks_root() {
        let dir = std::env::temp_dir().join(format!("wot-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let p = dir.join("wot-cache.json");
        let set: HashSet<String> = [key('a'), key('b')].into_iter().collect();
        save_cache(&p, &key('a'), 2, &set);
        assert_eq!(load_cache(&p, &key('a'), 2).unwrap(), set);
        assert!(load_cache(&p, &key('c'), 2).is_none());
        assert!(load_cache(&p, &key('a'), 1).is_none());
        std::fs::remove_dir_all(&dir).ok();
    }
}
