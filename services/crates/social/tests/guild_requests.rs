//! A guild's join requests and invitations (#1235 part 1): the fixture's signed request and invitation (the vectors
//! `Guild`'s Cairo tests redeem) are taken and handed to whoever may redeem them, and to them only; each refusal has its
//! code (another Guild's address or guild, a spent nonce, an expiry past or too far, a second pending request, and
//! game-core's `requestRefusal` and `inviteRefusal`); a request or an invitation leaves the lists once its player's nonce
//! moves on chain, at its expiry, and when it is cancelled or declined.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use common::{Server, TempFile, Writer, chain_id, fixture, guild_contract, refused};
use paved_protocol::wire::guild::{GuildRequestRow, InvitationPost, InvitationRow, JoinRequestPost, MyGuild};
use paved_protocol::wire::social::{ErrorCode, Page};
use paved_protocol::{Felt, Invitation, JoinRequest, Signature, TypedMessage};
use paved_social::guild_requests::Kept;
use paved_social::levels::GuildFacts;
use paved_social::store::{Store, hex};
use serde_json::Value;

const GUILD: u64 = 7;
/// The fixture's messages' expiry.
const EXPIRY: u64 = 1_796_716_800;
/// A day before it: the service's clock in these tests.
const NOW: u64 = EXPIRY - 86_400;

/// The fixture's signed `primary` vector (`key` 0, on `SN_SEPOLIA`): its message and its signature.
fn vector(primary: &str) -> (Value, Signature) {
    let vectors = fixture("typed-data")["vectors"].as_array().unwrap().clone();
    let v = vectors
        .into_iter()
        .find(|v| v["typedData"]["primaryType"] == primary && v["typedData"]["domain"]["chainId"] == "SN_SEPOLIA")
        .unwrap();
    let felt = |name: &str| Felt::from_hex(v["signature"][name].as_str().unwrap()).unwrap();
    (
        v["typedData"]["message"].clone(),
        Signature {
            r: felt("r"),
            s: felt("s"),
        },
    )
}

/// The indexer's guild 7: `members` with their ranks, its join type, and its requirements (level, crowns).
fn guild(server: &Server, members: &[(Felt, u8)], join_type: u64, requirements: (u64, u64)) {
    let mut members = members.to_vec();
    members.sort();
    let facts = GuildFacts {
        head: 10,
        members: members.iter().map(|m| m.0).collect(),
        ranks: members.iter().map(|m| m.1).collect(),
        join_type,
        requirements,
        changed: (1, 1),
        changes: vec![(1, 1)],
        whole: true,
        answer: None,
    };
    server.indexer.5.lock().unwrap().insert(GUILD, facts);
}

fn nonce(server: &Server, player: Felt, nonce: u64) {
    server.chain.3.lock().unwrap().insert(player, nonce);
}

fn start(name: &str) -> (TempFile, Server) {
    let file = TempFile::new(name);
    let server = Server::start(&file, Arc::new(AtomicU64::new(NOW)));
    (file, server)
}

/// `writer`'s request to `guild_id` with `nonce`, expiring at `expiry`, signed.
fn request(writer: &Writer, guild_id: u64, nonce: u64, expiry: u64, message: &str) -> JoinRequestPost {
    let request = JoinRequest {
        guild: guild_contract(),
        guild_id: guild_id.into(),
        player: writer.account,
        nonce: nonce.into(),
        expiry,
    };
    let signature = writer.sign(request.message_hash(chain_id(), writer.account));
    JoinRequestPost {
        request,
        message: message.into(),
        signature,
    }
}

fn resign(writer: &Writer, mut post: JoinRequestPost) -> JoinRequestPost {
    post.signature = writer.sign(post.request.message_hash(chain_id(), writer.account));
    post
}

/// `inviter`'s invitation of `invitee` to guild 7 with `nonce`, expiring at `expiry`, signed.
fn invitation(inviter: &Writer, invitee: Felt, nonce: u64, expiry: u64) -> InvitationPost {
    let invitation = Invitation {
        guild: guild_contract(),
        guild_id: GUILD.into(),
        inviter: inviter.account,
        invitee,
        nonce: nonce.into(),
        expiry,
    };
    let signature = inviter.sign(invitation.message_hash(chain_id(), inviter.account));
    InvitationPost { invitation, signature }
}

fn post(server: &Server, path: &str, token: &str, body: Value) -> (u16, String) {
    server.send("POST", path, Some(token), &body.to_string())
}

fn ask(server: &Server, token: &str, post: &JoinRequestPost) -> (u16, String) {
    self::post(
        server,
        &format!("/v1/guilds/{GUILD}/requests"),
        token,
        serde_json::to_value(post).unwrap(),
    )
}

fn invite(server: &Server, token: &str, post: &InvitationPost) -> (u16, String) {
    self::post(
        server,
        &format!("/v1/guilds/{GUILD}/invitations"),
        token,
        serde_json::to_value(post).unwrap(),
    )
}

/// The answer of a `GET`, read as the type its use asks.
macro_rules! read {
    ($server:expr, $path:expr, $token:expr) => {{
        let (path, (status, body)) = (&$path, $server.request("GET", &$path, Some($token)));
        assert_eq!(status, 200, "{path}: {body}");
        serde_json::from_str(&body).unwrap()
    }};
}

fn requests(server: &Server, token: &str) -> Vec<GuildRequestRow> {
    let page: Page<GuildRequestRow> = read!(server, format!("/v1/guilds/{GUILD}/requests"), token);
    page.items
}

fn my_invitations(server: &Server, token: &str) -> Vec<InvitationRow> {
    let page: Page<InvitationRow> = read!(server, "/v1/me/invitations", token);
    page.items
}

#[test]
fn the_fixtures_request_is_kept_for_the_ranks_that_answer_until_its_nonce_moves_or_it_ends() {
    let (_file, server) = start("requests");
    let alice = Writer::new(&server, 0, 5);
    let bob = Writer::new(&server, 1, 5);
    let carol = Felt::from(0xca201u32);
    let carol_token = server.session(carol, Felt::ONE);
    guild(&server, &[(bob.account, 2), (carol, 0)], 2, (0, 0));

    // The fixture's request, its signature as `Guild`'s tests redeem it, is taken as signed.
    let (message, signature) = vector("JoinRequest");
    let fixture = JoinRequestPost {
        request: serde_json::from_value(message).unwrap(),
        message: "Let me in".into(),
        signature,
    };
    assert_eq!(fixture.request.player, alice.account);
    assert_eq!(ask(&server, &alice.token, &fixture).0, 204);

    // Handed to the ranks that answer (a Veteran), not to a Recruit or another player.
    let list = requests(&server, &bob.token);
    assert_eq!(list.len(), 1);
    assert_eq!(
        (&list[0].request, list[0].signature),
        (&fixture.request, fixture.signature)
    );
    assert_eq!((list[0].message.as_str(), list[0].sent_at), ("Let me in", NOW));
    assert_eq!(list[0].applicant.address, hex(alice.account));
    let path = format!("/v1/guilds/{GUILD}/requests");
    assert_eq!(
        refused(server.request("GET", &path, Some(&carol_token))),
        (422, ErrorCode::Rank)
    );
    assert_eq!(
        refused(server.request("GET", &path, Some(&alice.token))),
        (422, ErrorCode::NotInGuild)
    );
    let mine: MyGuild = read!(&server, "/v1/me/guild", &alice.token);
    assert_eq!(mine.request.map(|r| r.request), Some(fixture.request.clone()));
    let theirs: MyGuild = read!(&server, "/v1/me/guild", &bob.token);
    assert_eq!(theirs.badge, 1);

    // One pending request at a time, whatever the guild.
    let second = request(&alice, GUILD, 0, NOW + 3600, "");
    assert_eq!(
        refused(ask(&server, &alice.token, &second)),
        (422, ErrorCode::RequestPending)
    );

    // Her nonce raised on chain (`cancel_signed`, or any change of her membership): the request is gone, and one with
    // the new nonce is taken.
    nonce(&server, alice.account, 1);
    assert!(requests(&server, &bob.token).is_empty());
    let mine: MyGuild = read!(&server, "/v1/me/guild", &alice.token);
    assert!(mine.request.is_none());
    assert_eq!(refused(ask(&server, &alice.token, &second)), (400, ErrorCode::Invalid));
    let third = request(&alice, GUILD, 1, NOW + 3600, "");
    assert_eq!(ask(&server, &alice.token, &third).0, 204);

    // Cancelled by its player.
    assert_eq!(
        server.request("POST", "/v1/me/request/cancel", Some(&alice.token)).0,
        204
    );
    assert!(requests(&server, &bob.token).is_empty());
    let cancel = server.request("POST", "/v1/me/request/cancel", Some(&alice.token));
    assert_eq!(refused(cancel), (422, ErrorCode::NoRequest));

    // Declined by a Veteran, not by a Recruit; an acceptance is the chain's.
    assert_eq!(ask(&server, &alice.token, &third).0, 204);
    let answer = format!("/v1/guilds/{GUILD}/requests/{:#x}/answer", alice.account);
    let no = || serde_json::json!({ "accept": false });
    assert_eq!(
        refused(post(&server, &answer, &carol_token, no())),
        (422, ErrorCode::Rank)
    );
    let yes = serde_json::json!({ "accept": true });
    assert_eq!(
        refused(post(&server, &answer, &bob.token, yes)),
        (400, ErrorCode::Invalid)
    );
    assert_eq!(post(&server, &answer, &bob.token, no()).0, 204);
    assert!(requests(&server, &bob.token).is_empty());
    assert_eq!(
        refused(post(&server, &answer, &bob.token, no())),
        (422, ErrorCode::NoRequest)
    );

    // Gone at its expiry.
    let short = request(&alice, GUILD, 1, NOW + 60, "");
    assert_eq!(ask(&server, &alice.token, &short).0, 204);
    assert_eq!(requests(&server, &bob.token).len(), 1);
    server.at(NOW + 60);
    assert!(requests(&server, &bob.token).is_empty());
}

#[test]
fn a_request_is_refused_with_its_code() {
    let (_file, server) = start("request-refusals");
    let alice = Writer::new(&server, 0, 5);
    let bob = Writer::new(&server, 1, 5);
    guild(&server, &[(bob.account, 4)], 2, (0, 0));
    nonce(&server, alice.account, 2);
    let ok = request(&alice, GUILD, 2, NOW + 3600, "hello");
    let refusal = |post: &JoinRequestPost| refused(ask(&server, &alice.token, post));

    // The form: another Guild contract or guild, a spent nonce or one not yet hers, an expiry past or too far, another
    // player, a signature not hers.
    let mut other = ok.clone();
    other.request.guild = Felt::from(0xbadu32);
    assert_eq!(refusal(&resign(&alice, other)), (400, ErrorCode::Invalid));
    let mut other = request(&alice, GUILD + 1, 2, NOW + 3600, "");
    assert_eq!(refused(ask(&server, &alice.token, &other)), (400, ErrorCode::Invalid));
    for n in [1, 3] {
        assert_eq!(
            refusal(&request(&alice, GUILD, n, NOW + 3600, "")),
            (400, ErrorCode::Invalid),
            "nonce {n}"
        );
    }
    assert_eq!(refusal(&request(&alice, GUILD, 2, NOW, "")), (400, ErrorCode::Invalid));
    assert_eq!(
        refusal(&request(&alice, GUILD, 2, NOW + 7 * 86_400 + 1, "")),
        (400, ErrorCode::Invalid)
    );
    other = request(&bob, GUILD, 0, NOW + 3600, "");
    assert_eq!(refusal(&other), (400, ErrorCode::Invalid));
    let mut forged = ok.clone();
    forged.signature = bob.sign(ok.request.message_hash(chain_id(), alice.account));
    assert_eq!(refusal(&forged), (401, ErrorCode::BadSignature));

    // game-core's `requestRefusal`, in its order.
    guild(&server, &[(bob.account, 4), (alice.account, 0)], 2, (0, 0));
    assert_eq!(refusal(&ok), (422, ErrorCode::MemberAlready));
    let elsewhere = GuildFacts {
        members: vec![alice.account],
        ranks: vec![0],
        ..GuildFacts::default()
    };
    server.indexer.5.lock().unwrap().insert(GUILD + 1, elsewhere);
    guild(&server, &[(bob.account, 4)], 2, (0, 0));
    assert_eq!(refusal(&ok), (422, ErrorCode::InGuild));
    server.indexer.5.lock().unwrap().remove(&(GUILD + 1));
    guild(&server, &[(bob.account, 4)], 1, (0, 0));
    assert_eq!(refusal(&ok), (422, ErrorCode::Open));
    guild(&server, &[(bob.account, 4)], 3, (0, 0));
    assert_eq!(refusal(&ok), (422, ErrorCode::InviteOnly));
    guild(&server, &[(bob.account, 4)], 2, (0, 0));
    let long = request(&alice, GUILD, 2, NOW + 3600, &"é".repeat(101));
    assert_eq!(refusal(&long), (422, ErrorCode::MessageLength));
    assert_eq!(
        ask(
            &server,
            &alice.token,
            &request(&alice, GUILD, 2, NOW + 3600, &"é".repeat(100))
        )
        .0,
        204
    );
    assert_eq!(
        server.request("POST", "/v1/me/request/cancel", Some(&alice.token)).0,
        204
    );
    let full: Vec<_> = (1..=50u32).map(|n| (Felt::from(n), 0)).collect();
    guild(&server, &full, 2, (0, 0));
    assert_eq!(refusal(&ok), (422, ErrorCode::Full));
    guild(&server, &[(bob.account, 4)], 2, (6, 0));
    assert_eq!(refusal(&ok), (422, ErrorCode::LevelLow));
    guild(&server, &[(bob.account, 4)], 2, (5, 100));
    server.indexer.6.lock().unwrap().insert(alice.account, 99);
    assert_eq!(refusal(&ok), (422, ErrorCode::CrownsLow));
    server.indexer.6.lock().unwrap().insert(alice.account, 100);
    assert_eq!(ask(&server, &alice.token, &ok).0, 204);
    assert_eq!(refusal(&ok), (422, ErrorCode::RequestPending));

    // No such guild; the indexer or the chain down.
    let eight = serde_json::to_value(request(&alice, 8, 2, NOW + 3600, "")).unwrap();
    assert_eq!(
        refused(post(&server, "/v1/guilds/8/requests", &alice.token, eight)),
        (404, ErrorCode::NotFound)
    );
    server.chain.2.store(true, Ordering::SeqCst);
    assert_eq!(refusal(&ok), (503, ErrorCode::ChainUnavailable));
    let list = format!("/v1/guilds/{GUILD}/requests");
    assert_eq!(
        refused(server.request("GET", &list, Some(&bob.token))),
        (503, ErrorCode::ChainUnavailable)
    );
    server.chain.2.store(false, Ordering::SeqCst);
    server.indexer.1.store(true, Ordering::SeqCst);
    assert_eq!(refusal(&ok), (503, ErrorCode::ChainUnavailable));
}

#[test]
fn the_fixtures_invitation_is_kept_for_its_invitee_and_the_ranks_that_invite() {
    let (_file, server) = start("invitations");
    let alice = Writer::new(&server, 0, 5);
    let bob = Writer::new(&server, 1, 5);
    let carol = Felt::from(0xca201u32);
    let carol_token = server.session(carol, Felt::ONE);
    guild(&server, &[(alice.account, 1), (carol, 0)], 3, (0, 0));
    nonce(&server, bob.account, 3);

    // The fixture's invitation, by a Member, as `Guild`'s tests redeem it.
    let (message, signature) = vector("Invitation");
    let fixture = InvitationPost {
        invitation: serde_json::from_value(message).unwrap(),
        signature,
    };
    assert_eq!(
        (fixture.invitation.inviter, fixture.invitation.invitee),
        (alice.account, bob.account)
    );
    assert_eq!(invite(&server, &alice.token, &fixture).0, 204);
    let mine = my_invitations(&server, &bob.token);
    assert_eq!(mine.len(), 1);
    assert_eq!(
        (&mine[0].invitation, mine[0].signature),
        (&fixture.invitation, fixture.signature)
    );
    assert_eq!(
        (mine[0].guild, mine[0].sent_at, mine[0].expires_at),
        (GUILD, NOW, EXPIRY)
    );
    assert_eq!(mine[0].inviter.address, hex(alice.account));
    let me: MyGuild = read!(&server, "/v1/me/guild", &bob.token);
    assert_eq!((me.invitations.len(), me.badge, me.unread), (1, 1, 0));
    let path = format!("/v1/guilds/{GUILD}/invitations");
    let sent: Page<InvitationRow> = read!(&server, path, &alice.token);
    assert_eq!(sent.items, mine);
    assert_eq!(
        refused(server.request("GET", &path, Some(&carol_token))),
        (422, ErrorCode::Rank)
    );
    assert_eq!(
        refused(server.request("GET", &path, Some(&bob.token))),
        (422, ErrorCode::NotInGuild)
    );
    assert!(my_invitations(&server, &alice.token).is_empty());

    // Once per guild and invitee while it is open; declined by its invitee; an acceptance is the chain's.
    let again = invitation(&alice, bob.account, 3, NOW + 3600);
    assert_eq!(
        refused(invite(&server, &alice.token, &again)),
        (422, ErrorCode::InvitedAlready)
    );
    let answer = format!("/v1/me/invitations/{GUILD}/answer");
    let (no, yes) = (
        || serde_json::json!({ "accept": false }),
        serde_json::json!({ "accept": true }),
    );
    assert_eq!(
        refused(post(&server, &answer, &bob.token, yes)),
        (400, ErrorCode::Invalid)
    );
    assert_eq!(post(&server, &answer, &bob.token, no()).0, 204);
    assert!(my_invitations(&server, &bob.token).is_empty());
    assert_eq!(
        refused(post(&server, &answer, &bob.token, no())),
        (404, ErrorCode::NotFound)
    );

    // Gone once the invitee's nonce moves (redeemed, or any change of their membership).
    assert_eq!(invite(&server, &alice.token, &again).0, 204);
    nonce(&server, bob.account, 4);
    assert!(my_invitations(&server, &bob.token).is_empty());
    let sent: Page<InvitationRow> = read!(&server, path, &alice.token);
    assert!(sent.items.is_empty());

    // Gone at its expiry.
    assert_eq!(
        invite(&server, &alice.token, &invitation(&alice, bob.account, 4, NOW + 60)).0,
        204
    );
    server.at(NOW + 60);
    assert!(my_invitations(&server, &bob.token).is_empty());
}

#[test]
fn an_invitation_is_refused_with_its_code() {
    let (_file, server) = start("invitation-refusals");
    let alice = Writer::new(&server, 0, 5);
    let bob = Writer::new(&server, 1, 5);
    let carol = Felt::from(0xca201u32);
    guild(&server, &[(alice.account, 3)], 2, (0, 0));
    nonce(&server, bob.account, 1);
    let ok = invitation(&alice, bob.account, 1, NOW + 3600);
    let refusal = |post: &InvitationPost| refused(invite(&server, &alice.token, post));

    // The form.
    assert_eq!(
        refusal(&invitation(&alice, alice.account, 0, NOW + 3600)),
        (422, ErrorCode::SelfTarget)
    );
    let mut other = ok.clone();
    other.invitation.guild = Felt::from(0xbadu32);
    other.signature = alice.sign(other.invitation.message_hash(chain_id(), alice.account));
    assert_eq!(refusal(&other), (400, ErrorCode::Invalid));
    assert_eq!(
        refusal(&invitation(&alice, bob.account, 0, NOW + 3600)),
        (400, ErrorCode::Invalid)
    );
    assert_eq!(
        refusal(&invitation(&alice, bob.account, 1, NOW)),
        (422, ErrorCode::InviteExpired)
    );
    let far = invitation(&alice, bob.account, 1, NOW + 7 * 86_400 + 1);
    assert_eq!(refusal(&far), (400, ErrorCode::Invalid));
    let mut forged = ok.clone();
    forged.signature = bob.sign(ok.invitation.message_hash(chain_id(), alice.account));
    assert_eq!(refusal(&forged), (401, ErrorCode::BadSignature));
    let by_bob = invitation(&bob, carol, 0, NOW + 3600);
    assert_eq!(
        refused(invite(&server, &bob.token, &by_bob)),
        (422, ErrorCode::NotInGuild)
    );

    // game-core's `inviteRefusal`, in its order.
    guild(&server, &[(alice.account, 0)], 2, (0, 0));
    assert_eq!(refusal(&ok), (422, ErrorCode::Rank));
    guild(&server, &[(alice.account, 1), (bob.account, 0)], 2, (0, 0));
    assert_eq!(refusal(&ok), (422, ErrorCode::MemberAlready));
    guild(&server, &[(alice.account, 1)], 2, (0, 0));
    let block = || serde_json::json!({ "target": format!("{:#x}", alice.account) });
    assert_eq!(post(&server, "/v1/me/block", &bob.token, block()).0, 204);
    assert_eq!(refusal(&ok), (422, ErrorCode::Blocked));
    assert_eq!(post(&server, "/v1/me/unblock", &bob.token, block()).0, 204);
    let mut full: Vec<_> = (1..=49u32).map(|n| (Felt::from(n), 0)).collect();
    full.push((alice.account, 1));
    guild(&server, &full, 2, (0, 0));
    assert_eq!(refusal(&ok), (422, ErrorCode::Full));

    // 20 an hour per member (Dave's: Alice's count holds her forged one).
    let mut dave = Writer::keyed(Felt::from(0xda7eu32), Felt::from(0x5eed_u32));
    dave.token = server.session(dave.account, dave.key);
    guild(&server, &[(dave.account, 1)], 2, (0, 0));
    let mut sent = (0..21u32).map(|n| {
        invite(
            &server,
            &dave.token,
            &invitation(&dave, Felt::from(0x1000 + n), 0, NOW + 3600),
        )
    });
    for n in 0..20 {
        assert_eq!(sent.next().unwrap().0, 204, "{n}");
    }
    assert_eq!(refused(sent.next().unwrap()), (429, ErrorCode::RateLimited));
    server.at(NOW + 3600);
    let later = invitation(&dave, Felt::from(0x2000u32), 0, NOW + 7200);
    assert_eq!(invite(&server, &dave.token, &later).0, 204);
}

#[test]
fn of_two_sent_at_once_only_the_first_is_kept_and_an_older_nonce_never_replaces_a_newer() {
    let (file, server) = start("races");
    let alice = Writer::new(&server, 0, 5);
    let bob = Writer::new(&server, 1, 5);
    let eight = GuildFacts {
        members: vec![bob.account],
        ranks: vec![4],
        join_type: 2,
        ..GuildFacts::default()
    };
    server.indexer.5.lock().unwrap().insert(GUILD + 1, eight);
    guild(&server, &[(bob.account, 4)], 2, (0, 0));

    // The interleaving of two submissions that both read no pending request: the second write keeps nothing.
    let store = Store::open(&file.0).unwrap();
    let (to_seven, to_eight) = (
        request(&alice, GUILD, 0, NOW + 3600, "a"),
        request(&alice, GUILD + 1, 0, NOW + 3600, "b"),
    );
    assert_eq!(store.keep_request(GUILD, 10, &to_seven, NOW).unwrap(), Kept::Kept);
    assert_eq!(store.keep_request(GUILD + 1, 10, &to_eight, NOW).unwrap(), Kept::Same);
    let kept = |store: &Store| {
        store
            .request_of(alice.account, NOW)
            .unwrap()
            .map(|r| (r.guild, r.nonce))
    };
    assert_eq!(kept(&store), Some((GUILD, 0)));
    // A request whose nonce moved is replaced; a delayed one naming the older nonce (its checks began before a
    // `cancel_signed`) never replaces it.
    let moved = request(&alice, GUILD + 1, 1, NOW + 3600, "c");
    assert_eq!(store.keep_request(GUILD + 1, 10, &moved, NOW).unwrap(), Kept::Kept);
    assert_eq!(kept(&store), Some((GUILD + 1, 1)));
    assert_eq!(store.keep_request(GUILD, 10, &to_seven, NOW).unwrap(), Kept::Spent);
    assert_eq!(kept(&store), Some((GUILD + 1, 1)));
    assert!(store.drop_request(alice.account, None, None).unwrap());
    let older = invitation(&bob, alice.account, 0, NOW + 3600);
    let newer = invitation(&bob, alice.account, 1, NOW + 3600);
    assert_eq!(store.keep_invitation(GUILD, 10, &older, NOW).unwrap(), Kept::Kept);
    assert_eq!(store.keep_invitation(GUILD, 10, &older, NOW).unwrap(), Kept::Same);
    assert_eq!(store.keep_invitation(GUILD, 10, &newer, NOW).unwrap(), Kept::Kept);
    assert_eq!(store.keep_invitation(GUILD, 10, &older, NOW).unwrap(), Kept::Spent);
    let open = store.invitations(Some(GUILD), Some(alice.account), NOW).unwrap();
    assert_eq!(open.iter().map(|i| i.nonce).collect::<Vec<_>>(), [1]);
    assert!(store.drop_invitation(GUILD, alice.account, None).unwrap());

    // Over HTTP, two requests to two guilds sent at once: one is kept, the other is refused `request-pending`.
    for round in 0..10 {
        let answers = std::thread::scope(|scope| {
            let sends = [(GUILD, &to_seven), (GUILD + 1, &to_eight)].map(|(id, sent)| {
                let (server, token) = (&server, &alice.token);
                scope.spawn(move || {
                    let path = format!("/v1/guilds/{id}/requests");
                    post(server, &path, token, serde_json::to_value(sent).unwrap())
                })
            });
            sends.map(|s| s.join().unwrap())
        });
        let kept: Vec<_> = answers.iter().filter(|a| a.0 == 204).collect();
        assert_eq!(kept.len(), 1, "round {round}: {answers:?}");
        let other = answers.into_iter().find(|a| a.0 != 204).unwrap();
        assert_eq!(refused(other), (422, ErrorCode::RequestPending), "round {round}");
        assert_eq!(
            server.request("POST", "/v1/me/request/cancel", Some(&alice.token)).0,
            204
        );
    }
}
