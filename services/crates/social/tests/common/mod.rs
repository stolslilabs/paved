//! The social service's tests' harness: a database file, the chain's accounts and the indexer's levels as the tests
//! set them, and the service served on a free port with the test's clock.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used, dead_code)]

use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use paved_protocol::e2e::{self, Header, KeyPair, Scope};
use paved_protocol::franking::sealed_hash;
use paved_protocol::wire::chat::{ChatRow, KeyBinding, SealedEnvelope, WorldPost};
use paved_protocol::wire::indexer::{self, ApiHead, Envelope, GuildMemberRow, GuildRow, OkStatus};
use paved_protocol::wire::social::{ErrorCode, SocialError};
use paved_protocol::{
    Felt, Message, MessagingKey, Signature, TypedMessage, U256, WorldMessage, short_string, string_hash, verify,
};
use paved_social::accounts::{Accounts, Answer};
use paved_social::levels::{Facts, FactsAnswer, GuildAnswer, GuildFacts, LevelAnswer, Levels, PlayerGuildAnswer};
use paved_social::store::Store;
use paved_social::{LoginSetup, Social, WorldSetup, routes};
use serde_json::Value;
use starknet_curve::curve_params::{EC_ORDER, GENERATOR};
use starknet_types_core::curve::ProjectivePoint;
use starknet_types_core::felt::NonZeroFelt;

pub const START: u64 = 1_800_000_000;

/// A fresh database file in the system's temporary folder, removed with its WAL files when dropped.
pub struct TempFile(pub PathBuf);

impl TempFile {
    pub fn new(name: &str) -> TempFile {
        let file =
            TempFile(std::env::temp_dir().join(format!("paved-social-frame-{}-{name}.sqlite", std::process::id())));
        file.remove();
        file
    }

    fn remove(&self) {
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", self.0.display()));
        }
    }
}

impl Drop for TempFile {
    fn drop(&mut self) {
        self.remove();
    }
}

/// The deployed accounts and their keys, as the tests set them; each judges a signature as OpenZeppelin's account does.
/// `rotation` is a key set right after the next key is read (a rotation between a login's two calls); `down` makes the
/// node fail every key read. An account of key 0 tells no key, and its contract takes any signature. Then the players'
/// nonces in `GUILD_CONTRACT` (0 for a player with none); `down` fails their reads too.
#[derive(Default)]
pub struct Chain(
    pub Mutex<HashMap<Felt, Felt>>,
    pub Mutex<Option<(Felt, Felt)>>,
    pub AtomicBool,
    pub Mutex<HashMap<Felt, u64>>,
);

impl Chain {
    pub fn key(&self, account: Felt) -> Option<Felt> {
        self.0.lock().unwrap().get(&account).copied()
    }
}

impl Accounts for Chain {
    fn is_valid_signature(&self, account: Felt, hash: Felt, signature: Signature) -> Answer<'_, bool> {
        let key = self.key(account);
        Box::pin(async move { Ok(key.map(|key| key == Felt::ZERO || verify(key, hash, &signature))) })
    }

    fn public_key(&self, account: Felt) -> Answer<'_, Felt> {
        let key = self.key(account);
        if let Some((account, key)) = self.1.lock().unwrap().take() {
            self.0.lock().unwrap().insert(account, key);
        }
        let down = self.2.load(Ordering::SeqCst);
        Box::pin(async move {
            if down {
                return Err(paved_chain::Error::Transport {
                    method: "starknet_call",
                    kind: "connect",
                });
            }
            Ok(key)
        })
    }

    fn guild_nonce(&self, guild: Felt, player: Felt) -> Answer<'_, u64> {
        let nonce = self.3.lock().unwrap().get(&player).copied().unwrap_or(0);
        let down = self.2.load(Ordering::SeqCst);
        Box::pin(async move {
            if down {
                return Err(paved_chain::Error::Transport {
                    method: "starknet_call",
                    kind: "connect",
                });
            }
            Ok((guild == guild_contract()).then_some(nonce))
        })
    }
}

/// The `Guild` contract's address: the one the fixture's signed requests and invitations name.
pub fn guild_contract() -> Felt {
    Felt::from_hex("0x7e1d5a3b2c4f60918273645566778899aabbccddeeff00112233445566778").unwrap()
}

/// The login's origin and chain: those of the fixture's signed `Login`.
pub const ORIGIN: &str = "https://social.paved.gg";

pub fn chain_id() -> Felt {
    short_string("SN_SEPOLIA").unwrap()
}

/// The indexer's levels, as the tests set them (1 for a player with none, as the indexer's); `down` fails every read and
/// `reads` counts them; then the names (a player the indexer knows has a name or a level), its head, the guilds and the
/// crowns. A player's guild is the one whose members name them.
#[derive(Default)]
pub struct Indexer(
    pub Mutex<HashMap<Felt, u64>>,
    pub AtomicBool,
    pub AtomicU64,
    pub Mutex<HashMap<Felt, String>>,
    pub Mutex<(u64, String)>,
    pub Mutex<HashMap<u64, GuildFacts>>,
    pub Mutex<HashMap<Felt, u64>>,
);

impl Levels for Indexer {
    fn level(&self, account: Felt) -> LevelAnswer<'_> {
        self.2.fetch_add(1, Ordering::SeqCst);
        let answer = match self.1.load(Ordering::SeqCst) {
            true => Err("the indexer is down".into()),
            false => Ok(self.0.lock().unwrap().get(&account).copied().unwrap_or(1)),
        };
        Box::pin(async move { answer })
    }

    fn facts(&self, account: Felt) -> FactsAnswer<'_> {
        let name = self.3.lock().unwrap().get(&account).cloned();
        let level = self.0.lock().unwrap().get(&account).copied();
        let known = name.is_some() || level.is_some();
        let head = self.4.lock().unwrap().clone();
        let level = self.level(account);
        Box::pin(async move {
            let level = if known { level.await? } else { 0 };
            Ok(Facts {
                head,
                known,
                name,
                level,
            })
        })
    }

    fn guild(&self, guild: u64) -> GuildAnswer<'_> {
        let answer = match self.1.load(Ordering::SeqCst) {
            true => Err("the indexer is down".into()),
            false => Ok(self.5.lock().unwrap().get(&guild).cloned().map(|f| answered(guild, f))),
        };
        Box::pin(async move { answer })
    }

    fn guild_of(&self, account: Felt) -> PlayerGuildAnswer<'_> {
        let answer = match self.1.load(Ordering::SeqCst) {
            true => Err("the indexer is down".into()),
            false => Ok(self
                .5
                .lock()
                .unwrap()
                .iter()
                .find(|(_, f)| f.members.contains(&account))
                .map(|(id, _)| *id)),
        };
        Box::pin(async move { answer })
    }

    fn crowns(&self, account: Felt) -> LevelAnswer<'_> {
        let answer = match self.1.load(Ordering::SeqCst) {
            true => Err("the indexer is down".into()),
            false => Ok(self.6.lock().unwrap().get(&account).copied().unwrap_or(0)),
        };
        Box::pin(async move { answer })
    }
}

/// `facts` with the indexer's answer they stand for, when the test set none: its card (guild `id`, named "Paved", of
/// `facts`' join type and requirements) and its members, read at `facts.head`.
pub fn answered(id: u64, mut facts: GuildFacts) -> GuildFacts {
    if facts.answer.is_some() {
        return facts;
    }
    let members: Vec<GuildMemberRow> = facts
        .members
        .iter()
        .zip(&facts.ranks)
        .map(|(m, r)| GuildMemberRow {
            player_id: m.to_fixed_hex_string(),
            rank: u64::from(*r),
            joined_at: 1,
        })
        .collect();
    let leader = members.iter().find(|m| m.rank == 4).map(|m| m.player_id.clone());
    facts.answer = Some(indexer::GuildAnswer {
        envelope: Envelope {
            version: 1,
            status: OkStatus::Ok,
            head: ApiHead {
                number: facts.head,
                hash: "0x1".into(),
                timestamp: 1,
            },
            behind: 0,
        },
        guild: GuildRow {
            guild_id: id,
            name: "Paved".into(),
            emblem: 0,
            join_type: facts.join_type,
            min_level: facts.requirements.0,
            min_crowns: facts.requirements.1,
            leader: leader.unwrap_or_default(),
            members: members.len() as u64,
            created_at: 1,
        },
        members,
    });
    facts
}

/// The service on `file`, served on a free port, its clock the test's.
pub struct Server {
    pub runtime: tokio::runtime::Runtime,
    pub addr: SocketAddr,
    pub social: Social,
    pub clock: Arc<AtomicU64>,
    pub chain: Arc<Chain>,
    pub indexer: Arc<Indexer>,
}

impl Server {
    pub fn start(file: &TempFile, clock: Arc<AtomicU64>) -> Server {
        Server::with_words(file, clock, Vec::new())
    }

    /// The same, the World's word list `words`.
    pub fn with_words(file: &TempFile, clock: Arc<AtomicU64>, words: Vec<String>) -> Server {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap();
        let read = Arc::clone(&clock);
        let chain = Arc::new(Chain::default());
        let login = LoginSetup {
            origin: ORIGIN.into(),
            chain_id: chain_id(),
            accounts: chain.clone(),
            guild: Some(guild_contract()),
        };
        let indexer = Arc::new(Indexer::default());
        let world = WorldSetup {
            levels: indexer.clone(),
            words,
        };
        let social = Social::new(Store::open(&file.0).unwrap(), login, world, move || {
            read.load(Ordering::SeqCst)
        })
        .unwrap();
        let router = axum::Router::new().nest("/v1", routes(social.clone()));
        let listener = runtime.block_on(tokio::net::TcpListener::bind("127.0.0.1:0")).unwrap();
        let addr = listener.local_addr().unwrap();
        let app = router.into_make_service_with_connect_info::<SocketAddr>();
        runtime.spawn(async move { axum::serve(listener, app).await });
        Server {
            runtime,
            addr,
            social,
            clock,
            chain,
            indexer,
        }
    }

    /// The status and the body of a request, with `token` as its bearer header.
    pub fn request(&self, method: &str, path: &str, token: Option<&str>) -> (u16, String) {
        self.send(method, path, token, "")
    }

    /// The same, with a body.
    pub fn send(&self, method: &str, path: &str, token: Option<&str>, body: &str) -> (u16, String) {
        let mut stream = TcpStream::connect(self.addr).unwrap();
        let auth = token
            .map(|t| format!("Authorization: Bearer {t}\r\n"))
            .unwrap_or_default();
        write!(
            stream,
            "{method} {path} HTTP/1.1\r\nHost: test\r\n{auth}Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        )
        .unwrap();
        let mut answer = String::new();
        stream.read_to_string(&mut answer).unwrap();
        let status = answer[9..12].parse().unwrap();
        let (head, body) = answer.split_once("\r\n\r\n").unwrap();
        if !body.is_empty() {
            assert!(head.to_lowercase().contains("content-type: application/json"), "{head}");
        }
        let body = body.to_owned();
        (status, body)
    }

    pub fn session(&self, account: Felt, key: Felt) -> String {
        self.runtime
            .block_on(self.social.start_session(account, key))
            .unwrap()
            .token
    }

    pub fn at(&self, now: u64) {
        self.clock.store(now, Ordering::SeqCst);
    }
}

pub fn refused(answer: (u16, String)) -> (u16, ErrorCode) {
    let error: SocialError = serde_json::from_str(&answer.1).unwrap_or_else(|_| panic!("a SocialError: {}", answer.1));
    (answer.0, error.code)
}

pub fn fixture(name: &str) -> Value {
    let path = format!("{}/../../fixtures/{name}.json", env!("CARGO_MANIFEST_DIR"));
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

/// A player of the fixture's test keys, signed in, writing with their own counter.
pub struct Writer {
    pub account: Felt,
    pub key: Felt,
    pub private: Felt,
    pub token: String,
    pub counter: u128,
}

impl Writer {
    pub fn new(server: &Server, n: usize, level: u64) -> Writer {
        let key = &fixture("typed-data")["keys"][n];
        let felt = |name: &str| Felt::from_hex(key[name].as_str().unwrap()).unwrap();
        let (account, public) = (felt("address"), felt("publicKey"));
        server.indexer.0.lock().unwrap().insert(account, level);
        Writer {
            account,
            key: public,
            private: felt("privateKey"),
            token: server.session(account, public),
            counter: 0,
        }
    }

    /// A player of the private key `private` at `account`, with no session (the load measure's).
    pub fn keyed(account: Felt, private: Felt) -> Writer {
        let generator = ProjectivePoint::from_affine_unchecked(GENERATOR.x(), GENERATOR.y());
        let key = (&generator * private).to_affine().unwrap().x();
        Writer {
            account,
            key,
            private,
            token: String::new(),
            counter: 0,
        }
    }

    /// Stark ECDSA, `s = k^-1 (hash + r * key) mod n`, with a nonce derived from the hash (the next one while `r` or
    /// `s^-1` is out of the range `protocol` takes).
    pub fn sign(&self, hash: Felt) -> Signature {
        let order = NonZeroFelt::from_felt_unchecked(EC_ORDER);
        let generator = ProjectivePoint::from_affine_unchecked(GENERATOR.x(), GENERATOR.y());
        let mut k = hash.mul_mod(&Felt::ONE, &order) + Felt::from(7u8);
        loop {
            let r = (&generator * k).to_affine().unwrap().x();
            let k_inv = k.mod_inverse(&order).unwrap();
            // Both terms are below n: their sum mod n, with no wrap at the field's prime.
            let (a, b) = (
                k_inv.mul_mod(&hash, &order),
                k_inv.mul_mod(&r.mul_mod(&self.private, &order), &order),
            );
            let s = if a >= EC_ORDER - b { a - (EC_ORDER - b) } else { a + b };
            let signature = Signature { r, s };
            if verify(self.key, hash, &signature) {
                return signature;
            }
            k += Felt::ONE;
        }
    }

    /// The signed message of `text`, answering `reply_to` (0 for none), at `at`, the counter risen.
    pub fn post(&mut self, text: &str, reply_to: u64, at: u64) -> WorldPost {
        self.counter += 1;
        let message = WorldMessage {
            conversation: "world".into(),
            sender: self.account,
            text_hash: string_hash(text),
            reply_to: reply_to.into(),
            at,
            counter: self.counter,
        };
        let signature = self.sign(message.message_hash(chain_id(), self.account));
        WorldPost {
            message,
            text: text.into(),
            signature,
        }
    }

    pub fn send(&self, server: &Server, post: &WorldPost) -> (u16, String) {
        server.send(
            "POST",
            "/v1/conversations/world",
            Some(&self.token),
            &serde_json::to_string(post).unwrap(),
        )
    }

    /// The refusal of `post`'s arguments, signed and sent.
    pub fn refused(&mut self, server: &Server, (text, reply_to, at): (&str, u64, u64)) -> (u16, ErrorCode) {
        let post = self.post(text, reply_to, at);
        refused(self.send(server, &post))
    }

    /// Writes `text` now; the row kept.
    pub fn write(&mut self, server: &Server, text: &str, reply_to: u64) -> ChatRow {
        let post = self.post(text, reply_to, server.clock.load(Ordering::SeqCst));
        let (status, body) = self.send(server, &post);
        assert_eq!(status, 200, "{body}");
        serde_json::from_str(&body).unwrap()
    }
}

pub fn now(server: &Server) -> u64 {
    server.clock.load(Ordering::SeqCst)
}

/// `writer`'s binding of `key`, signed, at `time`.
pub fn binding(writer: &Writer, key: &KeyPair, time: u64) -> String {
    let binding = MessagingKey {
        account: writer.account,
        public_key: U256::from_be_bytes(&key.public().bytes),
        key_version: key.public().version.into(),
        time,
    };
    let signature = writer.sign(binding.message_hash(chain_id(), writer.account));
    let accepted_at = None;
    serde_json::to_string(&KeyBinding {
        binding,
        signature,
        accepted_at,
    })
    .unwrap()
}

/// Publishes `writer`'s binding of `key` now: the status.
pub fn publish(server: &Server, writer: &Writer, key: &KeyPair) -> u16 {
    let body = binding(writer, key, now(server));
    server.send("POST", "/v1/keys", Some(&writer.token), &body).0
}

/// The private conversation of `a` and `b`.
pub fn conversation(a: &Writer, b: &Writer) -> String {
    let [x, y] = [e2e::player_key(a.account), e2e::player_key(b.account)];
    if x < y {
        format!("dm:{x}:{y}")
    } else {
        format!("dm:{y}:{x}")
    }
}

/// `text` sealed by `from` to `to` at `at`, the counter risen.
pub fn seal(
    from: &mut Writer,
    to: &Writer,
    (mine, theirs): (&KeyPair, &KeyPair),
    text: &str,
    at: u64,
) -> SealedEnvelope {
    from.counter += 1;
    let id = conversation(from, to);
    let versions = e2e::private_versions(&id, from.account, 1, 1).unwrap();
    let header = Header {
        conversation: id.clone(),
        sender: from.account,
        scope: Scope::Private { versions },
        at,
        counter: from.counter as u64,
        reply_to: None,
    };
    let key = e2e::conversation_key(&id, from.account, mine, &theirs.public()).unwrap();
    let sealed = e2e::seal(&key, &header, text, &mut |out: &mut [u8]| out.fill(9)).unwrap();
    let message = Message {
        conversation: id,
        sender: from.account,
        epoch: 0,
        sender_version: 1,
        reader_version: 1,
        at,
        counter: from.counter,
        sealed: sealed_hash(&sealed.nonce, &sealed.ciphertext),
        commitment: U256::from_be_bytes(&sealed.commitment),
    };
    let signature = from.sign(message.message_hash(chain_id(), from.account));
    SealedEnvelope {
        message,
        reply_to: None,
        nonce: STANDARD.encode(sealed.nonce),
        ciphertext: STANDARD.encode(&sealed.ciphertext),
        signature,
    }
}
