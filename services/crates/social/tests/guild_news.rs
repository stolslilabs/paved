//! A guild's description and announcements, and the joined read of its page (#1235 part 2): each write is refused with
//! game-core's code (the rank, read at the indexer's head, so an author demoted before it is refused; the lengths; another
//! member's announcement), the 20 latest announcements are kept, the read mark counts the unread ones in `MyGuild`, and
//! `GET /v1/guilds/{id}` serves the indexer's guild with the parts its bearer may see. Every text is signed by its author
//! (a `WorldMessage` on `guild:<id>:<kind>`) and kept with its signature; a text signed for another guild, kind,
//! announcement, author or text, too old, replayed, or not signed by the session's key is refused.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use common::{Server, TempFile, Writer, chain_id, guild_contract, now, refused};
use paved_protocol::wire::guild::{
    Announcement, AnnouncementPost, Announcements, GuildDescription, GuildPage, JoinRequestPost, MyGuild,
};
use paved_protocol::wire::social::ErrorCode;
use paved_protocol::{Felt, JoinRequest, TypedMessage, WorldMessage, string_hash};
use paved_social::levels::GuildFacts;
use paved_social::store::{Store, hex};
use serde_json::Value;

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

/// A signed-in player at `n`, with a key of their own.
fn player(server: &Server, n: u32) -> Writer {
    let mut writer = Writer::keyed(Felt::from(n), Felt::from(n + 0x5eed));
    writer.token = server.session(writer.account, writer.key);
    writer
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

/// `writer`'s text of guild 7's `kind`, aimed at `reply_to`, signed now with their next counter.
fn signed(server: &Server, writer: &mut Writer, (kind, reply_to): (&str, u64), text: &str) -> AnnouncementPost {
    writer.counter += 1;
    let message = WorldMessage {
        conversation: format!("guild:{GUILD}:{kind}"),
        sender: writer.account,
        text_hash: string_hash(text),
        reply_to: reply_to.into(),
        at: now(server),
        counter: writer.counter,
    };
    let signature = writer.sign(message.message_hash(chain_id(), writer.account));
    AnnouncementPost {
        text: text.into(),
        message,
        signature,
    }
}

fn submit(server: &Server, (method, path): (&str, &str), writer: &Writer, post: &AnnouncementPost) -> (u16, String) {
    send(server, method, path, &writer.token, serde_json::to_value(post).unwrap())
}

const POST: (&str, &str) = ("POST", "/v1/guilds/7/announcements");

fn announce(server: &Server, writer: &mut Writer, text: &str) -> (u16, String) {
    let post = signed(server, writer, ("announcements", 0), text);
    submit(server, POST, writer, &post)
}

fn posted(server: &Server, writer: &mut Writer, text: &str) -> Announcement {
    let (status, body) = announce(server, writer, text);
    assert_eq!(status, 200, "{body}");
    serde_json::from_str(&body).unwrap()
}

fn edit(server: &Server, writer: &mut Writer, id: u64, text: &str) -> (u16, String) {
    let post = signed(server, writer, ("announcements", id), text);
    let path = format!("/v1/guilds/{GUILD}/announcements/{id}");
    submit(server, ("PUT", &path), writer, &post)
}

fn delete(server: &Server, writer: &mut Writer, id: u64) -> (u16, String) {
    let post = signed(server, writer, ("announcements", id), "");
    let path = format!("/v1/guilds/{GUILD}/announcements/{id}/delete");
    submit(server, ("POST", &path), writer, &post)
}

fn describe(server: &Server, writer: &mut Writer, text: &str) -> (u16, String) {
    let post = signed(server, writer, ("description", 0), text);
    submit(server, ("PUT", "/v1/guilds/7/description"), writer, &post)
}

#[test]
fn the_description_is_the_leaders_and_anyones_to_read() {
    let (_file, server) = start("guild-description");
    let mut leader = player(&server, 0x1ead);
    let mut officer = player(&server, 0x0ff1);
    let mut outsider = player(&server, 0x0a7);
    guild(&server, 10, &[(leader.account, 4), (officer.account, 3)]);
    let path = format!("/v1/guilds/{GUILD}/description");

    let none: GuildDescription = get!(server, path, None);
    assert_eq!((none.text.as_str(), none.edited_at), ("", None));
    assert_eq!(refused(describe(&server, &mut officer, "ours")), (422, ErrorCode::Rank));
    assert_eq!(
        refused(describe(&server, &mut outsider, "ours")),
        (422, ErrorCode::NotInGuild)
    );
    let long = "é".repeat(151);
    assert_eq!(
        refused(describe(&server, &mut leader, &long)),
        (422, ErrorCode::DescriptionLength)
    );
    let (status, body) = describe(&server, &mut leader, &"é".repeat(150));
    assert_eq!(status, 200, "{body}");
    let (status, body) = describe(&server, &mut leader, "Builders of the quay.");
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
    let mut leader = player(&server, 0x1ead);
    let mut veteran = player(&server, 0x0e7);
    let mut other = player(&server, 0x0e8);
    let mut member = player(&server, 0x3e3);
    let mut outsider = player(&server, 0x0a7);
    let ranks = [
        (leader.account, 4),
        (veteran.account, 2),
        (other.account, 2),
        (member.account, 1),
    ];
    guild(&server, 10, &ranks);
    let path = format!("/v1/guilds/{GUILD}/announcements");

    assert_eq!(refused(announce(&server, &mut member, "hello")), (422, ErrorCode::Rank));
    assert_eq!(
        refused(announce(&server, &mut outsider, "hello")),
        (422, ErrorCode::NotInGuild)
    );
    assert_eq!(
        refused(announce(&server, &mut veteran, " \n ")),
        (422, ErrorCode::AnnouncementEmpty)
    );
    let long = "a".repeat(501);
    assert_eq!(
        refused(announce(&server, &mut veteran, &long)),
        (422, ErrorCode::AnnouncementLength)
    );
    // A text is kept as signed, never changed by the service: one with spaces around it is refused.
    let padded = announce(&server, &mut veteran, "  Siege at dawn.  ");
    assert_eq!(refused(padded), (400, ErrorCode::Invalid));
    let first = posted(&server, &mut veteran, "Siege at dawn.");
    assert_eq!(
        (first.text.as_str(), first.at, first.edited_at),
        ("Siege at dawn.", NOW, None)
    );
    assert_eq!(first.author, hex(veteran.account));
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
        refused(edit(&server, &mut other, first.id, "mine")),
        (422, ErrorCode::NotAuthor)
    );
    assert_eq!(
        refused(edit(&server, &mut member, first.id, "mine")),
        (422, ErrorCode::Rank)
    );
    assert_eq!(
        refused(edit(&server, &mut veteran, 999, "x")),
        (404, ErrorCode::NotFound)
    );
    assert_eq!(
        refused(edit(&server, &mut veteran, first.id, "")),
        (422, ErrorCode::AnnouncementEmpty)
    );
    server.at(NOW + 5);
    let (status, body) = edit(&server, &mut leader, first.id, "Siege at noon.");
    assert_eq!(status, 200, "{body}");
    let edited: Announcement = serde_json::from_str(&body).unwrap();
    assert_eq!(
        (edited.text.as_str(), edited.at, edited.edited_at),
        ("Siege at noon.", NOW, Some(NOW + 5))
    );
    assert_eq!(
        refused(delete(&server, &mut other, first.id)),
        (422, ErrorCode::NotAuthor)
    );
    assert_eq!(delete(&server, &mut veteran, first.id).0, 204);
    assert_eq!(
        refused(delete(&server, &mut veteran, first.id)),
        (404, ErrorCode::NotFound)
    );

    // A Veteran demoted at the indexer's next head is refused, though they were a Veteran before.
    guild(
        &server,
        11,
        &[
            (leader.account, 4),
            (veteran.account, 0),
            (other.account, 2),
            (member.account, 1),
        ],
    );
    assert_eq!(
        refused(announce(&server, &mut veteran, "still mine")),
        (422, ErrorCode::Rank)
    );
    guild(&server, 12, &ranks);

    // The 20 latest are kept, the newest first.
    for n in 0..22 {
        server.at(NOW + 10 + n);
        posted(&server, &mut other, &format!("news {n}"));
    }
    let news: Announcements = get!(server, path, Some(&member.token));
    let texts: Vec<_> = news.announcements.iter().map(|a| a.text.as_str()).collect();
    assert_eq!(texts.len(), 20);
    assert_eq!((texts[0], texts[19]), ("news 21", "news 2"));
    assert_eq!(news.unread, 20);
    let mine: Announcements = get!(server, path, Some(&other.token));
    assert_eq!(mine.unread, 0, "the author's own are never unread");
    assert_eq!(
        refused(server.request("GET", &path, Some(&outsider.token))),
        (422, ErrorCode::NotInGuild)
    );
}

#[test]
fn the_read_mark_counts_the_unread_in_my_guild() {
    let (_file, server) = start("guild-unread");
    let mut veteran = player(&server, 0x0e7);
    let member = player(&server, 0x3e3);
    guild(&server, 10, &[(veteran.account, 2), (member.account, 1)]);
    posted(&server, &mut veteran, "one");
    posted(&server, &mut veteran, "two");
    let me: MyGuild = get!(server, "/v1/me/guild", Some(&member.token));
    assert_eq!((me.unread, me.badge), (2, 2));

    server.at(NOW + 1);
    let read = format!("/v1/guilds/{GUILD}/announcements/read");
    assert_eq!(server.request("POST", &read, Some(&member.token)).0, 204);
    let me: MyGuild = get!(server, "/v1/me/guild", Some(&member.token));
    assert_eq!((me.unread, me.badge), (0, 0));
    server.at(NOW + 2);
    posted(&server, &mut veteran, "three");
    let me: MyGuild = get!(server, "/v1/me/guild", Some(&member.token));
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
    let mut leader = player(&server, 0x1ead);
    let member = player(&server, 0x3e3);
    let recruit = player(&server, 0x4ec);
    let outsider = player(&server, 0x0a7);
    guild(
        &server,
        10,
        &[(leader.account, 4), (member.account, 1), (recruit.account, 0)],
    );
    let applicant = Writer::new(&server, 0, 5);
    let path = format!("/v1/guilds/{GUILD}/requests");
    let ask = serde_json::to_value(request(&applicant)).unwrap();
    assert_eq!(send(&server, "POST", &path, &applicant.token, ask).0, 204);
    assert_eq!(describe(&server, &mut leader, "Builders.").0, 200);
    posted(&server, &mut leader, "Welcome.");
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
    let outside: GuildPage = get!(server, page, Some(&outsider.token));
    assert_eq!((outside.announcements, outside.badge), (None, 0));

    // A Recruit: the announcements; a Member: the invitations too; the Leader: the requests too.
    let seen = |w: &Writer| -> GuildPage { get!(server, page, Some(&w.token)) };
    let r = seen(&recruit);
    assert_eq!(r.announcements.map(|a| (a.announcements.len(), a.unread)), Some((1, 1)));
    assert_eq!((r.invitations, r.requests.is_some(), r.badge), (None, false, 1));
    let m = seen(&member);
    assert_eq!((m.invitations, m.requests.is_some()), (Some(vec![]), false));
    let l = seen(&leader);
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

#[test]
fn every_text_is_signed_by_its_author_for_its_guild_kind_and_announcement() {
    let (file, server) = start("guild-signatures");
    let mut leader = player(&server, 0x1ead);
    let mut veteran = player(&server, 0x0e7);
    guild(&server, 10, &[(leader.account, 4), (veteran.account, 2)]);
    let invalid = (400, ErrorCode::Invalid);

    // The form: another guild or kind, another text, another author, a time too far, a deletion of a text.
    let mut post = signed(&server, &mut veteran, ("announcements", 0), "hello");
    post.message.conversation = "guild:8:announcements".into();
    assert_eq!(refused(submit(&server, POST, &veteran, &post)), invalid);
    let post = signed(&server, &mut veteran, ("description", 0), "hello");
    assert_eq!(refused(submit(&server, POST, &veteran, &post)), invalid);
    let mut post = signed(&server, &mut veteran, ("announcements", 0), "hello");
    post.text = "goodbye".into();
    assert_eq!(refused(submit(&server, POST, &veteran, &post)), invalid);
    let post = signed(&server, &mut leader, ("announcements", 0), "hello");
    assert_eq!(refused(submit(&server, POST, &veteran, &post)), invalid);
    server.at(NOW - 301);
    let post = signed(&server, &mut veteran, ("announcements", 0), "hello");
    server.at(NOW);
    assert_eq!(refused(submit(&server, POST, &veteran, &post)), invalid);

    // A signature by another key than the session's.
    let mut post = signed(&server, &mut veteran, ("announcements", 0), "hello");
    post.signature = leader.sign(post.message.message_hash(chain_id(), veteran.account));
    assert_eq!(
        refused(submit(&server, POST, &veteran, &post)),
        (401, ErrorCode::BadSignature)
    );

    // Kept with its message and signature; sent again, it is a replay.
    let post = signed(&server, &mut veteran, ("announcements", 0), "Siege at dawn.");
    let (status, body) = submit(&server, POST, &veteran, &post);
    assert_eq!(status, 200, "{body}");
    let kept: Announcement = serde_json::from_str(&body).unwrap();
    let store = Store::open(&file.0).unwrap();
    let query = "SELECT message, signature FROM guild_announcements WHERE id = ?1";
    let row: (String, String) = store
        .read(|db| Ok(db.query_row(query, [kept.id as i64], |r| Ok((r.get(0)?, r.get(1)?)))?))
        .unwrap();
    assert_eq!(serde_json::from_str::<WorldMessage>(&row.0).unwrap(), post.message);
    assert_eq!(row.1, serde_json::to_string(&post.signature).unwrap());
    assert_eq!(refused(submit(&server, POST, &veteran, &post)), invalid);

    // An edit or a deletion names its announcement; a deletion signs the empty text.
    let path = format!("/v1/guilds/{GUILD}/announcements/{}", kept.id);
    let other = signed(&server, &mut veteran, ("announcements", kept.id + 1), "moved");
    assert_eq!(refused(submit(&server, ("PUT", &path), &veteran, &other)), invalid);
    let removal = format!("{path}/delete");
    let worded = signed(&server, &mut veteran, ("announcements", kept.id), "gone");
    assert_eq!(refused(submit(&server, ("POST", &removal), &veteran, &worded)), invalid);
    // The text kept is the one its kept message signs, after a post and after an edit; a padded edit is refused.
    let signs_its_text = |id: u64| {
        let query = "SELECT text, message FROM guild_announcements WHERE id = ?1";
        let (text, message): (String, String) = store
            .read(|db| Ok(db.query_row(query, [id as i64], |r| Ok((r.get(0)?, r.get(1)?)))?))
            .unwrap();
        let message: WorldMessage = serde_json::from_str(&message).unwrap();
        assert_eq!(message.text_hash, string_hash(&text), "{text}");
        text
    };
    assert_eq!(signs_its_text(kept.id), "Siege at dawn.");
    let padded = edit(&server, &mut veteran, kept.id, " Siege at noon.\n");
    assert_eq!(refused(padded), invalid);
    let (status, body) = edit(&server, &mut veteran, kept.id, "Siege at noon.");
    assert_eq!(status, 200, "{body}");
    assert_eq!(
        signs_its_text(kept.id),
        "Siege at noon.",
        "the edit's signature is kept"
    );
    assert_eq!(delete(&server, &mut veteran, kept.id).0, 204);

    // The description: its own kind, signed by the Leader, kept with its signature.
    let post = signed(&server, &mut leader, ("announcements", 0), "Builders.");
    let path = ("PUT", "/v1/guilds/7/description");
    assert_eq!(refused(submit(&server, path, &leader, &post)), invalid);
    assert_eq!(describe(&server, &mut leader, "Builders.").0, 200);
    let signature: String = store
        .read(|db| {
            Ok(
                db.query_row("SELECT signature FROM guild_descriptions WHERE guild = 7", [], |r| {
                    r.get(0)
                })?,
            )
        })
        .unwrap();
    assert!(signature.contains("\"r\""), "{signature}");
}
