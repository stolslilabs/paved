//! A guild's description and announcements, and the joined read of its page (#1235 part 2): each write is refused with
//! game-core's code (the rank, read at the indexer's head, so an author demoted before it is refused; the lengths; another
//! member's announcement), the 20 latest announcements are kept, the read mark counts the unread ones in `MyGuild`, and
//! `GET /v1/guilds/{id}` serves the indexer's guild with the parts its bearer may see.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use common::{Server, TempFile, Writer, chain_id, guild_contract, refused};
use paved_protocol::wire::guild::{Announcement, Announcements, GuildDescription, GuildPage, JoinRequestPost, MyGuild};
use paved_protocol::wire::social::ErrorCode;
use paved_protocol::{Felt, JoinRequest, TypedMessage};
use paved_social::levels::GuildFacts;
use paved_social::store::{Store, hex};
use serde_json::{Value, json};

const GUILD: u64 = 7;
const NOW: u64 = 1_796_000_000;

/// The indexer's guild 7 at block `head`: `members` with their ranks, by request, no requirements.
fn guild(server: &Server, head: u64, members: &[(Felt, u8)]) {
    let mut members = members.to_vec();
    members.sort();
    let facts = GuildFacts {
        head,
        members: members.iter().map(|m| m.0).collect(),
        ranks: members.iter().map(|m| m.1).collect(),
        join_type: 2,
        changed: (1, 1),
        changes: vec![(1, 1)],
        whole: true,
        ..GuildFacts::default()
    };
    server.indexer.5.lock().unwrap().insert(GUILD, facts);
}

fn start(name: &str) -> (TempFile, Server) {
    let file = TempFile::new(name);
    let server = Server::start(&file, Arc::new(AtomicU64::new(NOW)));
    (file, server)
}

/// A signed-in player at `n`, with no key (the service takes their session as it is).
fn player(server: &Server, n: u32) -> (Felt, String) {
    let account = Felt::from(n);
    (account, server.session(account, Felt::ONE))
}

fn send(server: &Server, method: &str, path: &str, token: &str, body: Value) -> (u16, String) {
    server.send(method, path, Some(token), &body.to_string())
}

/// The answer of a `GET` (`token`: its bearer, if any), read as the type its use asks.
macro_rules! get {
    ($server:expr, $path:expr, $token:expr) => {{
        let (path, (status, body)) = (&$path, $server.request("GET", &$path, $token));
        assert_eq!(status, 200, "{path}: {body}");
        serde_json::from_str(&body).unwrap()
    }};
}

fn announce(server: &Server, token: &str, text: &str) -> (u16, String) {
    let path = format!("/v1/guilds/{GUILD}/announcements");
    send(server, "POST", &path, token, json!({ "text": text }))
}

fn posted(server: &Server, token: &str, text: &str) -> Announcement {
    let (status, body) = announce(server, token, text);
    assert_eq!(status, 200, "{body}");
    serde_json::from_str(&body).unwrap()
}

fn edit(server: &Server, token: &str, id: u64, text: &str) -> (u16, String) {
    let path = format!("/v1/guilds/{GUILD}/announcements/{id}");
    send(server, "PUT", &path, token, json!({ "text": text }))
}

fn describe(server: &Server, token: &str, text: &str) -> (u16, String) {
    let path = format!("/v1/guilds/{GUILD}/description");
    send(server, "PUT", &path, token, json!({ "text": text }))
}

#[test]
fn the_description_is_the_leaders_and_anyones_to_read() {
    let (_file, server) = start("guild-description");
    let (leader, leader_token) = player(&server, 0x1ead);
    let (officer, officer_token) = player(&server, 0x0ff1);
    let (_, outsider) = player(&server, 0x0a7);
    guild(&server, 10, &[(leader, 4), (officer, 3)]);
    let path = format!("/v1/guilds/{GUILD}/description");

    let none: GuildDescription = get!(server, path, None);
    assert_eq!((none.text.as_str(), none.edited_at), ("", None));
    assert_eq!(
        refused(describe(&server, &officer_token, "ours")),
        (422, ErrorCode::Rank)
    );
    assert_eq!(
        refused(describe(&server, &outsider, "ours")),
        (422, ErrorCode::NotInGuild)
    );
    let long = "é".repeat(151);
    assert_eq!(
        refused(describe(&server, &leader_token, &long)),
        (422, ErrorCode::DescriptionLength)
    );
    let (status, body) = describe(&server, &leader_token, &"é".repeat(150));
    assert_eq!(status, 200, "{body}");
    let (status, body) = describe(&server, &leader_token, "Builders of the quay.");
    assert_eq!(status, 200, "{body}");
    let kept: GuildDescription = get!(server, path, None);
    assert_eq!(
        (kept.text.as_str(), kept.edited_at),
        ("Builders of the quay.", Some(NOW))
    );
    let other = server.request("GET", "/v1/guilds/8/description", None);
    assert_eq!(refused(other), (404, ErrorCode::NotFound));
}

#[test]
fn announcements_follow_the_ranks_at_the_served_head_and_keep_the_latest_20() {
    let (file, server) = start("guild-announcements");
    let (leader, leader_token) = player(&server, 0x1ead);
    let (veteran, veteran_token) = player(&server, 0x0e7);
    let (other, other_token) = player(&server, 0x0e8);
    let (member, member_token) = player(&server, 0x3e3);
    let (_, outsider) = player(&server, 0x0a7);
    let ranks = [(leader, 4), (veteran, 2), (other, 2), (member, 1)];
    guild(&server, 10, &ranks);
    let path = format!("/v1/guilds/{GUILD}/announcements");

    assert_eq!(
        refused(announce(&server, &member_token, "hello")),
        (422, ErrorCode::Rank)
    );
    assert_eq!(
        refused(announce(&server, &outsider, "hello")),
        (422, ErrorCode::NotInGuild)
    );
    assert_eq!(
        refused(announce(&server, &veteran_token, " \n ")),
        (422, ErrorCode::AnnouncementEmpty)
    );
    let long = "a".repeat(501);
    assert_eq!(
        refused(announce(&server, &veteran_token, &long)),
        (422, ErrorCode::AnnouncementLength)
    );
    let first = posted(&server, &veteran_token, "  Siege at dawn.  ");
    assert_eq!(
        (first.text.as_str(), first.at, first.edited_at),
        ("Siege at dawn.", NOW, None)
    );
    assert_eq!(first.author, hex(veteran));
    let kept_at = |id: u64| -> i64 {
        let store = Store::open(&file.0).unwrap();
        let query = "SELECT head FROM guild_announcements WHERE id = ?1";
        store
            .read(|db| Ok(db.query_row(query, [id as i64], |r| r.get(0))?))
            .unwrap()
    };
    assert_eq!(kept_at(first.id), 10, "the head the author's rank was checked at");

    // Edits and deletes: the author's own, the Leader's all; another Veteran's is refused.
    assert_eq!(
        refused(edit(&server, &other_token, first.id, "mine")),
        (422, ErrorCode::NotAuthor)
    );
    assert_eq!(
        refused(edit(&server, &member_token, first.id, "mine")),
        (422, ErrorCode::Rank)
    );
    assert_eq!(
        refused(edit(&server, &veteran_token, 999, "x")),
        (404, ErrorCode::NotFound)
    );
    assert_eq!(
        refused(edit(&server, &veteran_token, first.id, "")),
        (422, ErrorCode::AnnouncementEmpty)
    );
    server.at(NOW + 5);
    let (status, body) = edit(&server, &leader_token, first.id, "Siege at noon.");
    assert_eq!(status, 200, "{body}");
    let edited: Announcement = serde_json::from_str(&body).unwrap();
    assert_eq!(
        (edited.text.as_str(), edited.at, edited.edited_at),
        ("Siege at noon.", NOW, Some(NOW + 5))
    );
    let delete = |token: &str, id: u64| {
        let path = format!("/v1/guilds/{GUILD}/announcements/{id}/delete");
        server.request("POST", &path, Some(token))
    };
    assert_eq!(refused(delete(&other_token, first.id)), (422, ErrorCode::NotAuthor));
    assert_eq!(delete(&veteran_token, first.id).0, 204);
    assert_eq!(refused(delete(&veteran_token, first.id)), (404, ErrorCode::NotFound));

    // A Veteran demoted at the indexer's next head is refused, though they were a Veteran before.
    guild(&server, 11, &[(leader, 4), (veteran, 0), (other, 2), (member, 1)]);
    assert_eq!(
        refused(announce(&server, &veteran_token, "still mine")),
        (422, ErrorCode::Rank)
    );
    guild(&server, 12, &ranks);

    // The 20 latest are kept, the newest first.
    for n in 0..22 {
        server.at(NOW + 10 + n);
        posted(&server, &other_token, &format!("news {n}"));
    }
    let news: Announcements = get!(server, path, Some(&member_token));
    let texts: Vec<_> = news.announcements.iter().map(|a| a.text.as_str()).collect();
    assert_eq!(texts.len(), 20);
    assert_eq!((texts[0], texts[19]), ("news 21", "news 2"));
    assert_eq!(news.unread, 20);
    let mine: Announcements = get!(server, path, Some(&other_token));
    assert_eq!(mine.unread, 0, "the author's own are never unread");
    assert_eq!(
        refused(server.request("GET", &path, Some(&outsider))),
        (422, ErrorCode::NotInGuild)
    );
}

#[test]
fn the_read_mark_counts_the_unread_in_my_guild() {
    let (_file, server) = start("guild-unread");
    let (veteran, veteran_token) = player(&server, 0x0e7);
    let (member, member_token) = player(&server, 0x3e3);
    guild(&server, 10, &[(veteran, 2), (member, 1)]);
    posted(&server, &veteran_token, "one");
    posted(&server, &veteran_token, "two");
    let me: MyGuild = get!(server, "/v1/me/guild", Some(&member_token));
    assert_eq!((me.unread, me.badge), (2, 2));

    server.at(NOW + 1);
    let read = format!("/v1/guilds/{GUILD}/announcements/read");
    assert_eq!(server.request("POST", &read, Some(&member_token)).0, 204);
    let me: MyGuild = get!(server, "/v1/me/guild", Some(&member_token));
    assert_eq!((me.unread, me.badge), (0, 0));
    server.at(NOW + 2);
    posted(&server, &veteran_token, "three");
    let me: MyGuild = get!(server, "/v1/me/guild", Some(&member_token));
    assert_eq!((me.unread, me.badge), (1, 1));
}

/// `writer`'s signed request to guild 7 with nonce 0.
fn request(writer: &Writer) -> JoinRequestPost {
    let request = JoinRequest {
        guild: guild_contract(),
        guild_id: GUILD.into(),
        player: writer.account,
        nonce: 0u8.into(),
        expiry: NOW + 86_400,
    };
    let signature = writer.sign(request.message_hash(chain_id(), writer.account));
    JoinRequestPost {
        request,
        message: "let me in".into(),
        signature,
    }
}

#[test]
fn the_joined_read_serves_the_indexers_guild_and_what_its_viewer_may_see() {
    let (_file, server) = start("guild-page");
    let (leader, leader_token) = player(&server, 0x1ead);
    let (member, member_token) = player(&server, 0x3e3);
    let (recruit, recruit_token) = player(&server, 0x4ec);
    let (_, outsider) = player(&server, 0x0a7);
    guild(&server, 10, &[(leader, 4), (member, 1), (recruit, 0)]);
    let applicant = Writer::new(&server, 0, 5);
    let path = format!("/v1/guilds/{GUILD}/requests");
    let ask = serde_json::to_value(request(&applicant)).unwrap();
    assert_eq!(send(&server, "POST", &path, &applicant.token, ask).0, 204);
    assert_eq!(describe(&server, &leader_token, "Builders.").0, 200);
    posted(&server, &leader_token, "Welcome.");
    let page = format!("/v1/guilds/{GUILD}");

    // Anyone: the indexer's answer, flattened as it served it, and the description.
    let (status, body) = server.request("GET", &page, None);
    assert_eq!(status, 200, "{body}");
    let raw: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(
        (raw["head"]["number"].as_u64(), raw["guild"]["guild_id"].as_u64()),
        (Some(10), Some(GUILD))
    );
    assert_eq!(raw["members"].as_array().map(Vec::len), Some(3));
    let anyone: GuildPage = serde_json::from_str(&body).unwrap();
    assert_eq!(anyone.description.text, "Builders.");
    assert_eq!(
        (anyone.announcements, anyone.invitations, anyone.requests),
        (None, None, None)
    );
    assert_eq!(anyone.badge, 0);
    let outside: GuildPage = get!(server, page, Some(&outsider));
    assert_eq!((outside.announcements, outside.badge), (None, 0));

    // A Recruit: the announcements; a Member: the invitations too; the Leader: the requests too.
    let seen = |token: &str| -> GuildPage { get!(server, page, Some(token)) };
    let r = seen(&recruit_token);
    assert_eq!(r.announcements.map(|a| (a.announcements.len(), a.unread)), Some((1, 1)));
    assert_eq!((r.invitations, r.requests.is_some(), r.badge), (None, false, 1));
    let m = seen(&member_token);
    assert_eq!((m.invitations, m.requests.is_some()), (Some(vec![]), false));
    let l = seen(&leader_token);
    let requests = l.requests.unwrap();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].applicant.address, hex(applicant.account));
    assert_eq!(l.badge, 1, "the request; the Leader's own announcement is read");

    assert_eq!(
        refused(server.request("GET", "/v1/guilds/8", None)),
        (404, ErrorCode::NotFound)
    );
    server.indexer.1.store(true, Ordering::SeqCst);
    assert_eq!(
        refused(server.request("GET", &page, None)),
        (503, ErrorCode::ChainUnavailable)
    );
}
