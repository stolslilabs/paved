//! The World's levels and word list (#1233 part 2): a level read from the indexer is kept a minute, a level that cannot
//! be read is `chain-unavailable`; the word list file is read once, served with its version, and named in `/v1/config`.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use common::{START, Server, TempFile};
use paved_protocol::Felt;
use paved_protocol::wire::social::{ErrorCode, SocialConfig, WordList};
use paved_social::WorldSetup;
use paved_social::levels::LEVEL_KEPT_S;

#[test]
fn a_level_is_kept_a_minute_and_an_unreadable_one_is_chain_unavailable() {
    let file = TempFile::new("levels");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (alice, bob) = (Felt::from(0xa11ceu32), Felt::from(0xb0bu32));
    server.indexer.0.lock().unwrap().insert(alice, 3);
    let level = |account| server.runtime.block_on(server.social.level(account));
    let reads = || server.indexer.2.load(Ordering::SeqCst);

    // A player with no XP is level 1, as the indexer says.
    assert_eq!((level(alice).unwrap(), level(bob).unwrap(), reads()), (3, 1, 2));
    // Kept: a level-up within the minute is not seen, and the indexer is not asked again.
    server.indexer.0.lock().unwrap().insert(alice, 4);
    server.at(START + LEVEL_KEPT_S - 1);
    assert_eq!((level(alice).unwrap(), reads()), (3, 2));
    // The indexer down: a level kept still answers; one past its minute is refused.
    server.indexer.1.store(true, Ordering::SeqCst);
    assert_eq!(level(alice).unwrap(), 3);
    server.at(START + LEVEL_KEPT_S);
    assert_eq!(level(alice).unwrap_err().0.code, ErrorCode::ChainUnavailable);
    // Back up: read again.
    server.indexer.1.store(false, Ordering::SeqCst);
    assert_eq!((level(alice).unwrap(), reads()), (4, 4));
}

#[test]
fn the_word_list_is_served_with_its_version_and_named_in_the_config() {
    let words = WorldSetup::parse_words("# The World's list\nbadword\n\n  other  \n#skipped\n");
    assert_eq!(words, ["badword", "other"]);

    let file = TempFile::new("words");
    let server = Server::with_words(&file, Arc::new(AtomicU64::new(START)), words.clone());
    let (status, body) = server.request("GET", "/v1/words", None);
    assert_eq!(status, 200, "{body}");
    let list: WordList = serde_json::from_str(&body).unwrap();
    assert_eq!(list.words, words);
    assert_ne!(list.version, 0);
    let (_, body) = server.request("GET", "/v1/config", None);
    let config: SocialConfig = serde_json::from_str(&body).unwrap();
    assert_eq!(config.word_list_version, list.version);
    drop(server);

    // Another list, another version; none, version 0 and no word.
    let file = TempFile::new("words-other");
    let other = Server::with_words(&file, Arc::new(AtomicU64::new(START)), vec!["badword".into()]);
    let other: WordList = serde_json::from_str(&other.request("GET", "/v1/words", None).1).unwrap();
    assert_ne!(other.version, list.version);
    let file = TempFile::new("words-none");
    let none = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let none: WordList = serde_json::from_str(&none.request("GET", "/v1/words", None).1).unwrap();
    assert_eq!((none.version, none.words.len()), (0, 0));
}
