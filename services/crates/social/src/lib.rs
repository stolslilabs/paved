//! The social service (docs/architecture/services.md, sections 2 and 5): its store, login, the rules, the API and the
//! socket. This crate ships the routes the binary mounts under `/v1`. S1's frame (#1231): the database and its
//! migrations, the sessions and the bearer authentication, the rate limits' mechanism, `GET /v1/config` and the
//! refusals; then the login by a signed challenge (part 2); the follows and the blocks (S2, #1232), then their other
//! writes and presence (part 2), then the profiles and the follow status (part 3), the lists, the mutes and the
//! suggestions (part 4); and the World's rules (S3, #1233): its levels and word list, writing in it, then reading,
//! deleting and reporting, the events a socket resumes from, the socket, and the read marks and the overview; the key
//! directory (S4, #1234 part 1), the private conversations' messages (part 2), their requests and page (part 3),
//! the guilds' epochs and conversations (part 4); the guilds' join requests and invitations (S5, #1235 part 1), their
//! descriptions, announcements and the joined read of their page (part 2); the reports' queue and the moderators'
//! actions (S6, #1236 part 1); the retention job and the deletion of a player's data on request (part 2).

pub mod accounts;
pub mod auth;
pub mod deletion;
pub mod events;
pub mod follows;
pub mod guild_chat;
pub mod guild_news;
pub mod guild_requests;
pub mod keys;
pub mod levels;
pub mod limits;
pub mod login;
pub mod moderation;
pub mod presence;
pub mod private;
pub mod profiles;
pub mod reads;
pub mod refusal;
pub mod retention;
pub mod rules;
pub mod search;
pub mod socket;
pub mod store;
pub mod world;

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use axum::http::{Method, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post, put};
use axum::{Router, extract::State};
use paved_protocol::Felt;
use paved_protocol::wire::social::ErrorCode;

pub use auth::Player;
use limits::Limits;
pub use login::LoginSetup;
use refusal::{Refusal, json};
use store::Store;
pub use world::WorldSetup;

/// The seconds since the Unix epoch.
type Clock = dyn Fn() -> u64 + Send + Sync;

/// The service's state, shared by its routes.
#[derive(Clone)]
pub struct Social {
    inner: Arc<Inner>,
}

struct Inner {
    store: Store,
    limits: Limits,
    login: LoginSetup,
    world: WorldSetup,
    /// The levels read from the indexer, with when (`levels::LEVEL_KEPT_S`).
    levels: Mutex<HashMap<Felt, (u64, u64)>>,
    /// The profiles' facts read from the indexer, with when (`levels::FACTS_KEPT_S`), and the head of its latest answer.
    facts: Mutex<HashMap<Felt, (levels::Facts, u64)>>,
    head: Mutex<(u64, String)>,
    /// When each active player's presence was last written (`presence`).
    seen: Mutex<HashMap<Felt, u64>>,
    /// The World's events, as they are written, for the sockets.
    hub: socket::Hub,
    /// The World's last event `seq` in the file and when it was read (`world_head`): an event another process wrote
    /// (a moderator's deletion) is broadcast by no hub, so the sockets compare their cursor with it.
    world_head: Mutex<Option<(Instant, u64)>>,
    clock: Box<Clock>,
}

fn system_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

impl Social {
    /// The service on the database file at `path`, migrated to this build's version, its logins checked against `login`, the World's
    /// levels and words from `world`.
    pub fn open(path: impl AsRef<Path>, login: LoginSetup, world: WorldSetup) -> store::Result<Social> {
        Social::new(Store::open(path)?, login, world, system_now)
    }

    /// The service on `store`, its time read from `clock` (the tests'); `world`'s words seed the database's list while
    /// it has none (`moderation::seed_words`).
    pub fn new(
        store: Store,
        login: LoginSetup,
        world: WorldSetup,
        clock: impl Fn() -> u64 + Send + Sync + 'static,
    ) -> store::Result<Social> {
        moderation::seed_words(&store, &world.words)?;
        Ok(Social {
            inner: Arc::new(Inner {
                store,
                limits: Limits::default(),
                login,
                world,
                levels: Mutex::default(),
                facts: Mutex::default(),
                head: Mutex::default(),
                seen: Mutex::default(),
                hub: socket::Hub::default(),
                world_head: Mutex::default(),
                clock: Box::new(clock),
            }),
        })
    }

    /// Now, in seconds.
    pub fn now(&self) -> u64 {
        (self.inner.clock)()
    }

    /// The rate limits' counts.
    pub fn limits(&self) -> &Limits {
        &self.inner.limits
    }

    /// The World's last event `seq` in the file, read at most once a second for every socket together.
    pub(crate) async fn world_head(&self) -> Result<u64, Refusal> {
        // The machine's monotonic time, not the service's clock: the tests' clock stands still.
        let cached = *self.inner.world_head.lock().unwrap_or_else(|p| p.into_inner());
        if let Some((_, head)) = cached.filter(|(at, _)| at.elapsed() < Duration::from_secs(1)) {
            return Ok(head);
        }
        let head = self
            .db(|store| store.read(|db| Ok(events::head(db, world::WORLD)?)))
            .await?;
        *self.inner.world_head.lock().unwrap_or_else(|p| p.into_inner()) = Some((Instant::now(), head));
        Ok(head)
    }

    /// The World's word list, as the moderators keep it.
    pub async fn words(&self) -> Result<Vec<String>, Refusal> {
        self.db(|store| store.read(|db| Ok(moderation::words(db)?))).await
    }

    /// Runs `f` on the store, off the async workers; a failure is answered `internal`.
    pub async fn db<T: Send + 'static>(
        &self,
        f: impl FnOnce(&Store) -> store::Result<T> + Send + 'static,
    ) -> Result<T, Refusal> {
        let inner = Arc::clone(&self.inner);
        tokio::task::spawn_blocking(move || f(&inner.store))
            .await
            .map_err(|e| Refusal::internal(&e))?
            .map_err(Refusal::from)
    }
}

/// The social service's routes, mounted under `/v1` by `paved-services`.
pub fn routes(social: Social) -> Router {
    Router::new()
        .route("/health", get(health))
        .route("/config", get(config))
        .route("/session/challenge", post(login::challenge))
        .route("/session", post(login::session))
        .route("/logout", post(logout))
        .route("/me/follow", post(follows::follow))
        .route("/me/block", post(follows::block))
        .route("/me/unfollow", post(follows::unfollow))
        .route("/me/remove-follower", post(follows::remove_follower))
        .route("/me/unblock", post(follows::unblock))
        .route("/players", get(search::search))
        .route("/ranking/players", get(search::ranking))
        .route("/players/{address}", get(profiles::profile))
        .route("/players/{address}/follow", get(profiles::status))
        .route("/me/mute", post(follows::mute))
        .route("/me/unmute", post(follows::unmute))
        .route("/me/followers/seen", post(follows::see_followers))
        .route("/me/follows", get(profiles::lists))
        .route("/me/mutes", get(profiles::mutes))
        .route("/me/suggestions", get(profiles::suggestions))
        .route("/me/presence", get(presence::setting).put(presence::set))
        .route("/words", get(world::words))
        .route("/conversations/world", get(world::page).post(world::post))
        .route("/conversations/world/messages/{id}/delete", post(world::delete))
        .route("/reports", post(world::report))
        .route("/socket", get(socket::socket))
        .route("/keys", post(keys::publish))
        .route("/keys/{address}", get(keys::read))
        .route("/conversations/{id}", get(private::page).post(private::post))
        .route("/conversations/{id}/answer", post(private::answer_request))
        .route("/guilds/{id}/epochs", get(guild_chat::read).post(guild_chat::publish))
        .route("/guilds/{id}/epochs/current", get(guild_chat::current))
        .route("/guilds/{id}/epochs/request", post(guild_chat::request))
        .route(
            "/guilds/{id}/requests",
            get(guild_requests::requests).post(guild_requests::post_request),
        )
        .route(
            "/guilds/{id}/requests/{player}/answer",
            post(guild_requests::answer_request),
        )
        .route(
            "/guilds/{id}/invitations",
            get(guild_requests::invitations).post(guild_requests::post_invitation),
        )
        .route("/me/request/cancel", post(guild_requests::cancel_request))
        .route("/me/invitations", get(guild_requests::my_invitations))
        .route(
            "/me/invitations/{guild}/answer",
            post(guild_requests::answer_invitation),
        )
        .route("/me/guild", get(guild_requests::me))
        .route("/guilds/{id}", get(guild_news::page))
        .route(
            "/guilds/{id}/description",
            get(guild_news::description).put(guild_news::describe),
        )
        .route(
            "/guilds/{id}/announcements",
            get(guild_news::announcements).post(guild_news::post),
        )
        .route("/guilds/{id}/announcements/read", post(guild_news::read))
        .route("/guilds/{id}/announcements/{n}", put(guild_news::edit))
        .route("/guilds/{id}/announcements/{n}/delete", post(guild_news::delete))
        .route("/chat", get(reads::overview))
        .route("/conversations/world/read", post(reads::read))
        .route("/me/notice-seen", post(reads::notice_seen))
        .route("/me/chat-visited", post(reads::chat_visited))
        .fallback(not_found)
        .method_not_allowed_fallback(method_not_allowed)
        .with_state(social)
}

async fn health() -> Response {
    json(StatusCode::OK, r#"{"status":"ok","role":"social"}"#.into())
}

async fn config(State(social): State<Social>) -> Result<Response, Refusal> {
    let version = moderation::version(&social.words().await?);
    let body = serde_json::to_string(&rules::config(version)).map_err(|e| Refusal::internal(&e))?;
    Ok(json(StatusCode::OK, body))
}

/// `POST /v1/logout`: ends the request's session.
async fn logout(State(social): State<Social>, player: Player) -> Result<StatusCode, Refusal> {
    social.db(move |store| store.end_session(&player.token)).await?;
    Ok(StatusCode::NO_CONTENT)
}

async fn not_found() -> Response {
    Refusal::new(ErrorCode::NotFound, "no such route").into_response()
}

/// A route asked with a method it does not take: 405, as a refusal (`invalid`).
async fn method_not_allowed(method: Method) -> Response {
    let mut response =
        Refusal::new(ErrorCode::Invalid, format!("{method} is not a method of this route")).into_response();
    *response.status_mut() = StatusCode::METHOD_NOT_ALLOWED;
    response
}
