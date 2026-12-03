//! `paved-services`: the one binary of the off-chain services (docs/architecture/services.md, section 2), started with a
//! role. `indexer` and `social` run one service each (production: one process per role); `all` runs both in one process
//! on two ports (development and the end-to-end tests).
//!
//! The configuration comes from the flags, each with an environment variable of the same meaning. The chain's RPC URL
//! comes from the environment only (`PAVED_RPC_URL`), and is never logged: it can carry a provider's key.

use std::fmt;
use std::future::{Future, IntoFuture};
use std::net::{IpAddr, SocketAddr};
use std::path::PathBuf;
use std::time::Duration;

use axum::Router;
use clap::{Parser, ValueEnum};
use paved_social::Social;
use tokio::net::TcpListener;
use tokio::sync::watch;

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
        })
    }
}

/// A role's routes, under `/v1`.
fn app(role: Role, social: Option<&Social>) -> std::io::Result<Router> {
    let routes = match (role, social) {
        (Role::Social, Some(social)) => paved_social::routes(social.clone()),
        (Role::Social, None) => return Err(std::io::Error::other("the social service has no database")),
        (Role::Indexer | Role::All, _) => paved_indexer::routes(),
    };
    Ok(Router::new().nest("/v1", routes))
}

/// Binds every service, then serves until `shutdown` resolves; each server then finishes its requests in flight.
pub async fn run(config: Config, shutdown: impl Future<Output = ()>) -> std::io::Result<()> {
    tracing::info!(
        rpc_url = if config.rpc_url.is_some() { "set" } else { "unset" },
        "starting"
    );
    // The database first: a file refused (another service's, a newer version) stops the start before any port opens.
    let social = match &config.social_db {
        Some(path) => Some(Social::open(path).map_err(std::io::Error::other)?),
        None => None,
    };
    let (stop, stopped) = watch::channel(false);
    let mut servers = tokio::task::JoinSet::new();
    for service in &config.services {
        let listener = TcpListener::bind(service.addr).await?;
        tracing::info!(role = %service.role.name(), addr = %listener.local_addr()?, "listening");
        let mut stopped = stopped.clone();
        servers.spawn(
            axum::serve(listener, app(service.role, social.as_ref())?)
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

    fn args(argv: &[&str]) -> Args {
        Args::try_parse_from(std::iter::once("paved-services").chain(argv.iter().copied())).unwrap()
    }

    fn ports(config: &Config) -> Vec<(Role, u16)> {
        config.services.iter().map(|s| (s.role, s.addr.port())).collect()
    }

    #[test]
    fn each_role_has_its_default_port() {
        let c = |role| Config::new(&args(&["--role", role, "--social-db", "s.sqlite"]), None).unwrap();
        assert_eq!(ports(&c("indexer")), [(Role::Indexer, 8787)]);
        assert_eq!(ports(&c("social")), [(Role::Social, 8788)]);
        assert_eq!(ports(&c("all")), [(Role::Indexer, 8787), (Role::Social, 8788)]);
    }

    #[test]
    fn all_puts_the_social_service_after_the_port() {
        let c =
            |argv: &[&str]| ports(&Config::new(&args(&[argv, &["--social-db", "s.sqlite"]].concat()), None).unwrap());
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
        let db = ["--social-db", "s.sqlite"];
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
        let social = Config::new(&args(&["--role", "social", "--social-db", "s.sqlite"]), None).unwrap();
        assert_eq!(social.social_db, Some(PathBuf::from("s.sqlite")));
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
