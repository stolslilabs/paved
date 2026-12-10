//! `paved-services`: the one binary of the off-chain services (docs/architecture/services.md, section 2), started with a
//! role. `indexer` and `social` run one service each (production: one process per role); `all` runs both in one process
//! on two ports (development and the end-to-end tests).
//!
//! The configuration comes from the flags, each with an environment variable of the same meaning. The chain's RPC URL
//! comes from the environment only (`PAVED_RPC_URL`; on a devnet, the deployment file's local node by default), and is
//! never logged: it can carry a provider's key. The social service reads the chain's id from `--deployment` too, and the
//! node only for its login (`is_valid_signature`, an account's key). The indexer's flags are those of `@paved/indexer`'s `run` and `rebuild`
//! (`packages/indexer/README.md`).

use std::fmt;
use std::future::{Future, IntoFuture};
use std::net::{IpAddr, SocketAddr};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use axum::Router;
use clap::{Parser, ValueEnum};
use paved_chain::deployment::{default_rpc_url, read_deployment};
use paved_indexer::follow::{self, Depth, RANGE_SPAN};
use paved_indexer::names::{DEFAULT_NAMES_URL, names_enabled};
use paved_indexer::ratelimit::{DEFAULT_BURST, DEFAULT_RATE};
use paved_indexer::{api, service};
use paved_protocol::Felt;
use paved_social::{LoginSetup, Social, WorldSetup, accounts, levels};
use tokio::net::TcpListener;
use tokio::sync::watch;

pub mod admin;

/// The indexer's port when `--port` is not given (as the TypeScript indexer's).
pub const INDEXER_PORT: u16 = 8787;
/// The social service's port when `--port` is not given.
pub const SOCIAL_PORT: u16 = 8788;
/// The environment variable of the chain's RPC URL.
pub const RPC_URL_ENV: &str = "PAVED_RPC_URL";

/// What a process runs.
#[derive(Clone, Copy, Debug, PartialEq, Eq, ValueEnum)]
pub enum Role {
    Indexer,
    Social,
    /// Both, in one process, on two ports.
    All,
}

impl Role {
    /// The role's name, as `--role` takes it.
    pub fn name(self) -> &'static str {
        match self {
            Role::Indexer => "indexer",
            Role::Social => "social",
            Role::All => "all",
        }
    }
}

/// The flags, each also read from its environment variable.
#[derive(Debug, Parser)]
#[command(
    name = "paved-services",
    version,
    about = "The off-chain services of Paved, started with a role"
)]
pub struct Args {
    /// What this process runs.
    #[arg(long, env = "PAVED_ROLE", value_enum)]
    pub role: Role,
    /// The address to listen on.
    #[arg(long, env = "PAVED_HOST", default_value = "127.0.0.1")]
    pub host: IpAddr,
    /// The port: the role's own, or the indexer's with `--role all` (default 8787 for the indexer, 8788 for the social
    /// service; 0 is a free port).
    #[arg(long, env = "PAVED_PORT")]
    pub port: Option<u16>,
    /// With `--role all` only: the social service's port (default `--port` + 1, a free one when `--port` is 0).
    #[arg(long, env = "PAVED_SOCIAL_PORT")]
    pub social_port: Option<u16>,
    /// After SIGTERM, the seconds the requests in flight have to finish; the connections still open are then dropped
    /// (a client that never finishes its request cannot hold the process).
    #[arg(long, env = "PAVED_SHUTDOWN_GRACE", default_value_t = 10)]
    pub shutdown_grace: u64,
    /// The social service's database file (required with `--role social` or `all`): its own, never the indexer's;
    /// created and migrated at start. Its data cannot be rebuilt: it is the file the backups copy.
    #[arg(long, env = "PAVED_SOCIAL_DB")]
    pub social_db: Option<PathBuf>,
    /// The social service's origin as its clients reach it, `scheme://host[:port]` (required with `--role social` or
    /// `all`): the login's challenge names it, so a challenge signed for another service is refused.
    #[arg(long, env = "PAVED_SOCIAL_ORIGIN", value_parser = origin)]
    pub social_origin: Option<String>,
    /// The indexer the social service reads the players' levels from, `scheme://host[:port]` (required with
    /// `--role social` or `all`; with `all` too, so that the World's check reads the indexer production runs).
    #[arg(long, env = "PAVED_SOCIAL_INDEXER", value_parser = origin)]
    pub social_indexer: Option<String>,
    /// The World's word list (`GET /v1/words`): one word a line, blank lines and `#` comments skipped; none, no word is
    /// filtered.
    #[arg(long, env = "PAVED_SOCIAL_WORDS")]
    pub social_words: Option<PathBuf>,
    #[command(flatten)]
    pub indexer: IndexerArgs,
}

/// The indexer's flags (roles `indexer` and `all`), as `@paved/indexer`'s.
#[derive(Debug, Clone, clap::Args)]
pub struct IndexerArgs {
    /// The deployment file followed (`contracts/deployments/<network>.json`): the addresses, the first block, the chain
    /// (the social service's logins are signed for its chain).
    #[arg(long, env = "PAVED_DEPLOYMENT")]
    pub deployment: Option<PathBuf>,
    /// The indexer's SQLite file.
    #[arg(long, env = "PAVED_DB")]
    pub db: Option<PathBuf>,
    /// Empties the database first, then follows from the deployment's block.
    #[arg(long, env = "PAVED_REBUILD")]
    pub rebuild: bool,
    /// Milliseconds between two looks at the node when idle.
    #[arg(long, env = "PAVED_POLL", default_value_t = 1000, value_parser = clap::value_parser!(u64).range(1..))]
    pub poll: u64,
    /// The history kept: a number of blocks, or `l1` (down to the last L1-accepted block).
    #[arg(long, env = "PAVED_DEPTH", default_value = "l1", value_parser = depth)]
    pub depth: Depth,
    /// Blocks applied in one step.
    #[arg(long, env = "PAVED_BATCH", default_value_t = 100, value_parser = clap::value_parser!(u64).range(1..))]
    pub batch: u64,
    /// The widest range read at once below the L1-accepted block (0: block by block).
    #[arg(long, env = "PAVED_RANGE", default_value_t = RANGE_SPAN)]
    pub range: u64,
    /// Blocks read at once above it (1: one after the other).
    #[arg(long, env = "PAVED_CONCURRENCY", default_value_t = 8, value_parser = clap::value_parser!(u64).range(1..))]
    pub concurrency: u64,
    /// Blocks below the tip checked again for a reorganisation.
    #[arg(long, env = "PAVED_RECHECK", default_value_t = 10)]
    pub recheck: u64,
    /// Milliseconds between two such checks.
    #[arg(long, env = "PAVED_RECHECK_EVERY", default_value_t = 10_000, value_parser = clap::value_parser!(u64).range(1..))]
    pub recheck_every: u64,
    /// An origin answered with `access-control-allow-origin` (repeatable; none: the same origin only).
    #[arg(long = "allow-origin", env = "PAVED_ALLOW_ORIGINS", value_delimiter = ',', value_parser = origin)]
    pub allow_origins: Vec<String>,
    /// Requests a second per client address (0: no limit).
    #[arg(long, env = "PAVED_RATE", default_value_t = DEFAULT_RATE as u64)]
    pub rate: u64,
    /// The burst of a client address.
    #[arg(long, env = "PAVED_BURST", default_value_t = DEFAULT_BURST as u64, value_parser = clap::value_parser!(u64).range(1..))]
    pub burst: u64,
    /// Display names looked up (Cartridge usernames), whatever the network (default: on for sepolia and mainnet only).
    #[arg(long, env = "PAVED_NAMES")]
    pub names: bool,
    /// No display names looked up, whatever the network.
    #[arg(long, env = "PAVED_NO_NAMES")]
    pub no_names: bool,
    /// The names' lookup.
    #[arg(long, env = "PAVED_NAMES_URL", default_value = DEFAULT_NAMES_URL)]
    pub names_url: String,
}

fn depth(value: &str) -> Result<Depth, String> {
    match value {
        "l1" => Ok(Depth::L1),
        n => match n.parse::<u64>() {
            Ok(blocks) if blocks >= 1 => Ok(Depth::Blocks(blocks)),
            _ => Err("a number of blocks of at least 1, or l1".into()),
        },
    }
}

fn origin(value: &str) -> Result<String, String> {
    match url::Url::parse(value) {
        Ok(url) if url.origin().ascii_serialization() == value => Ok(value.to_owned()),
        _ => Err("an origin, scheme://host[:port]".into()),
    }
}

/// The chain's RPC URL. Its `Debug` shows nothing of the URL, so a logged configuration never prints it.
#[derive(Clone)]
pub struct RpcUrl(String);

impl RpcUrl {
    /// The URL itself, for the client that calls it; never for a log line.
    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for RpcUrl {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("RpcUrl(<redacted>)")
    }
}

/// One service to start: its role (`Indexer` or `Social`) and its address.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Service {
    pub role: Role,
    pub addr: SocketAddr,
}

/// The resolved configuration of a process.
#[derive(Debug)]
pub struct Config {
    pub services: Vec<Service>,
    pub rpc_url: Option<RpcUrl>,
    pub shutdown_grace: Duration,
    pub social_db: Option<PathBuf>,
    pub social_origin: Option<String>,
    pub social_indexer: Option<String>,
    pub social_words: Option<PathBuf>,
    pub indexer: IndexerArgs,
}

impl Config {
    /// The configuration from the flags and the RPC URL read from the environment (`None` when unset or empty).
    pub fn new(args: &Args, rpc_url: Option<String>) -> Result<Self, String> {
        let at = |role, port| Service {
            role,
            addr: SocketAddr::new(args.host, port),
        };
        if args.social_port.is_some() && args.role != Role::All {
            return Err("--social-port is for --role all only".into());
        }
        if args.social_db.is_none() && args.role != Role::Indexer {
            return Err("--social-db (PAVED_SOCIAL_DB) is required with --role social or all".into());
        }
        if args.social_origin.is_none() && args.role != Role::Indexer {
            return Err("--social-origin (PAVED_SOCIAL_ORIGIN) is required with --role social or all".into());
        }
        if args.social_indexer.is_none() && args.role != Role::Indexer {
            return Err("--social-indexer (PAVED_SOCIAL_INDEXER) is required with --role social or all".into());
        }
        let services = match args.role {
            Role::Indexer => vec![at(Role::Indexer, args.port.unwrap_or(INDEXER_PORT))],
            Role::Social => vec![at(Role::Social, args.port.unwrap_or(SOCIAL_PORT))],
            Role::All => {
                let port = args.port.unwrap_or(INDEXER_PORT);
                let social = match (args.social_port, port) {
                    (Some(p), _) => p,
                    (None, 0) => 0,
                    (None, p) => p
                        .checked_add(1)
                        .ok_or("--port 65535 leaves no port for the social service")?,
                };
                vec![at(Role::Indexer, port), at(Role::Social, social)]
            }
        };
        Ok(Self {
            services,
            shutdown_grace: Duration::from_secs(args.shutdown_grace),
            rpc_url: rpc_url.filter(|u| !u.is_empty()).map(RpcUrl),
            social_db: args.social_db.clone().filter(|_| args.role != Role::Indexer),
            social_origin: args.social_origin.clone(),
            social_indexer: args.social_indexer.clone(),
            social_words: args.social_words.clone(),
            indexer: args.indexer.clone(),
        })
    }

    /// The node's URL: the environment's, or the deployment file's local node on a devnet.
    fn node(&self, deployment: &paved_chain::deployment::Deployment) -> Result<String, String> {
        match &self.rpc_url {
            Some(url) => Ok(url.expose().to_owned()),
            None => Ok(default_rpc_url(deployment)
                .ok_or(format!("no RPC URL: {RPC_URL_ENV}"))?
                .to_owned()),
        }
    }

    /// The social service's login when the process runs it (its origin, the deployment's chain, the node's accounts),
    /// and its World's (the indexer's levels, the word list read).
    pub fn social_setup(&self) -> Result<Option<(LoginSetup, WorldSetup)>, String> {
        let Some(origin) = self.social_origin.clone().filter(|_| self.social_db.is_some()) else {
            return Ok(None);
        };
        let path = self.indexer.deployment.as_ref().ok_or("--deployment is required")?;
        let deployment = read_deployment(path).map_err(|e| e.to_string())?;
        let chain_id = Felt::from_hex(&deployment.chain_id).map_err(|_| "the deployment's chain_id is not a felt")?;
        let rpc = accounts::Rpc::new(&self.node(&deployment)?)?;
        let indexer = levels::Indexer::new(self.social_indexer.as_deref().ok_or("--social-indexer is required")?)?;
        let words = match &self.social_words {
            Some(path) => WorldSetup::parse_words(
                &std::fs::read_to_string(path).map_err(|e| format!("--social-words {}: {e}", path.display()))?,
            ),
            None => Vec::new(),
        };
        let guild = match &deployment.addresses.guild {
            Some(address) => Some(Felt::from_hex(address).map_err(|_| "the deployment's guild is not an address")?),
            None => None,
        };
        let login = LoginSetup {
            origin,
            chain_id,
            accounts: Arc::new(rpc),
            guild,
        };
        Ok(Some((
            login,
            WorldSetup {
                levels: Arc::new(indexer),
                words,
            },
        )))
    }

    /// The indexer's setup when the process runs one: its deployment file read, its node and its database named.
    pub fn indexer_setup(&self) -> Result<Option<service::Setup>, String> {
        if !self.services.iter().any(|s| s.role == Role::Indexer) {
            return Ok(None);
        }
        let a = &self.indexer;
        let path = a.deployment.as_ref().ok_or("--deployment is required")?;
        let deployment = read_deployment(path).map_err(|e| e.to_string())?;
        let db = a.db.clone().ok_or("--db is required")?;
        let rpc_url = self.node(&deployment)?;
        let names = names_enabled(&deployment.network, a.no_names, a.names).then(|| a.names_url.clone());
        if names
            .as_deref()
            .is_some_and(|url| url::Url::parse(url).map_or(true, |u| !matches!(u.scheme(), "http" | "https")))
        {
            return Err("--names-url must be an http(s) URL".into());
        }
        Ok(Some(service::Setup {
            names,
            deployment,
            rpc_url,
            db,
            rebuild: a.rebuild,
            follow: follow::Options {
                depth: a.depth,
                batch: a.batch,
                concurrency: a.concurrency,
                range: a.range,
                recheck_depth: a.recheck,
                recheck_every: Duration::from_millis(a.recheck_every),
            },
            poll: Duration::from_millis(a.poll),
            api: api::Options {
                allowed_origins: a.allow_origins.clone(),
                rate: a.rate as f64,
                burst: a.burst as f64,
            },
        }))
    }
}

/// Binds every service, then serves until `shutdown` resolves; each server then finishes its requests in flight. The
/// indexer (`indexer`, its setup) also follows the chain meanwhile; the social service checks its logins and its World's
/// messages with `social`.
pub async fn run(
    config: Config,
    mut indexer: Option<service::Setup>,
    social: Option<(LoginSetup, WorldSetup)>,
    shutdown: impl Future<Output = ()>,
) -> std::io::Result<()> {
    tracing::info!(
        rpc_url = if config.rpc_url.is_some() { "set" } else { "unset" },
        "starting"
    );
    // The database first: a file refused (another service's, a newer version) stops the start before any port opens.
    let social = match (&config.social_db, social) {
        (Some(path), Some((login, world))) => Some(Social::open(path, login, world).map_err(std::io::Error::other)?),
        _ => None,
    };
    // The retention job (`paved_social::retention`): at once, then once a day, until the process stops.
    let retention = social.clone().map(paved_social::retention::spawn);
    let (stop, stopped) = watch::channel(false);
    let mut servers = tokio::task::JoinSet::new();
    for service in &config.services {
        let app = match service.role {
            Role::Social => {
                let social = social
                    .clone()
                    .ok_or_else(|| std::io::Error::other("the social service has no database"))?;
                Router::new().nest("/v1", paved_social::routes(social))
            }
            Role::Indexer | Role::All => {
                let setup = indexer
                    .take()
                    .ok_or_else(|| std::io::Error::other("no indexer setup"))?;
                let (app, follow) = service::start(setup, stopped.clone()).map_err(std::io::Error::other)?;
                servers.spawn(async move { follow.await.map_err(std::io::Error::other) });
                app
            }
        };
        let listener = TcpListener::bind(service.addr).await?;
        tracing::info!(role = %service.role.name(), addr = %listener.local_addr()?, "listening");
        let mut stopped = stopped.clone();
        servers.spawn(
            axum::serve(listener, app.into_make_service_with_connect_info::<SocketAddr>())
                .with_graceful_shutdown(async move {
                    let _ = stopped.wait_for(|s| *s).await;
                })
                .into_future(),
        );
    }
    // A server that stops on its own (an error) stops the others too.
    let mut result = Ok(());
    tokio::select! {
        () = shutdown => {}
        Some(done) = servers.join_next() => result = settle(done, result),
    }
    let _ = stop.send(true);
    if let Some(retention) = retention {
        retention.abort();
    }
    let drain = async {
        while let Some(done) = servers.join_next().await {
            result = settle(done, std::mem::replace(&mut result, Ok(())));
        }
    };
    if tokio::time::timeout(config.shutdown_grace, drain).await.is_err() {
        tracing::warn!(
            grace_s = config.shutdown_grace.as_secs(),
            "connections still open: dropped"
        );
        servers.abort_all();
    }
    tracing::info!("stopped");
    result
}

/// Folds a server's end into the run's result, logging a failure.
fn settle(
    done: Result<std::io::Result<()>, tokio::task::JoinError>,
    result: std::io::Result<()>,
) -> std::io::Result<()> {
    match done.map_err(std::io::Error::other).and_then(|r| r) {
        Ok(()) => result,
        Err(e) => {
            tracing::error!(error = %e, "a server stopped");
            Err(e)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SOCIAL: [&str; 6] = [
        "--social-db",
        "s.sqlite",
        "--social-origin",
        "http://o",
        "--social-indexer",
        "http://i",
    ];

    fn args(argv: &[&str]) -> Args {
        Args::try_parse_from(std::iter::once("paved-services").chain(argv.iter().copied())).unwrap()
    }

    fn ports(config: &Config) -> Vec<(Role, u16)> {
        config.services.iter().map(|s| (s.role, s.addr.port())).collect()
    }

    #[test]
    fn each_role_has_its_default_port() {
        let c = |role| Config::new(&args(&[&["--role", role][..], &SOCIAL].concat()), None).unwrap();
        assert_eq!(ports(&c("indexer")), [(Role::Indexer, 8787)]);
        assert_eq!(ports(&c("social")), [(Role::Social, 8788)]);
        assert_eq!(ports(&c("all")), [(Role::Indexer, 8787), (Role::Social, 8788)]);
    }

    #[test]
    fn all_puts_the_social_service_after_the_port() {
        let c = |argv: &[&str]| ports(&Config::new(&args(&[argv, &SOCIAL[..]].concat()), None).unwrap());
        assert_eq!(
            c(&["--role", "all", "--port", "9000"]),
            [(Role::Indexer, 9000), (Role::Social, 9001)]
        );
        assert_eq!(
            c(&["--role", "all", "--port", "0"]),
            [(Role::Indexer, 0), (Role::Social, 0)]
        );
        assert_eq!(
            c(&["--role", "all", "--port", "9000", "--social-port", "7000"]),
            [(Role::Indexer, 9000), (Role::Social, 7000)]
        );
        let db = SOCIAL;
        assert!(Config::new(&args(&[&["--role", "all", "--port", "65535"][..], &db].concat()), None).is_err());
        assert!(
            Config::new(
                &args(&[&["--role", "social", "--social-port", "7000"][..], &db].concat()),
                None
            )
            .is_err()
        );
    }

    #[test]
    fn the_social_service_needs_its_database_and_the_indexer_ignores_it() {
        assert!(Config::new(&args(&["--role", "social"]), None).is_err());
        assert!(Config::new(&args(&["--role", "all"]), None).is_err());
        assert!(Config::new(&args(&["--role", "social", "--social-db", "s.sqlite"]), None).is_err());
        assert!(Config::new(&args(&[&["--role", "social"][..], &SOCIAL[..4]].concat()), None).is_err());
        let social = Config::new(&args(&[&["--role", "social"][..], &SOCIAL].concat()), None).unwrap();
        assert_eq!(social.social_db, Some(PathBuf::from("s.sqlite")));
        assert!(
            Args::try_parse_from(["paved-services", "--role", "social", "--social-origin", "http://o/path"]).is_err()
        );
        let indexer = Config::new(&args(&["--role", "indexer", "--social-db", "s.sqlite"]), None).unwrap();
        assert_eq!(indexer.social_db, None);
    }

    #[test]
    fn an_unknown_role_is_refused() {
        let parsed = Args::try_parse_from(["paved-services", "--role", "chat"]);
        assert!(parsed.is_err());
        assert!(Args::try_parse_from(["paved-services"]).is_err());
    }

    #[test]
    fn the_rpc_url_is_never_printed() {
        let config = Config::new(
            &args(&["--role", "indexer"]),
            Some("https://rpc.example/v1/key-123".into()),
        )
        .unwrap();
        assert_eq!(
            config.rpc_url.as_ref().map(RpcUrl::expose),
            Some("https://rpc.example/v1/key-123")
        );
        assert!(!format!("{config:?}").contains("key-123"));
        assert!(
            Config::new(&args(&["--role", "indexer"]), Some(String::new()))
                .unwrap()
                .rpc_url
                .is_none()
        );
    }
}
