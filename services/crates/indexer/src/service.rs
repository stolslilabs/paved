//! The indexer's process (#1226), as `@paved/indexer`'s `main.ts` runs it: the store opened (or rebuilt) for the
//! deployment, the follow loop on the node, and the read API over the store. The API answers from the start (`loading`
//! until a block is served); the follow loop first checks that the node is the deployment's chain, waiting for a node
//! that does not answer, and a node of another chain stops the process. A halted indexer keeps answering `halted` until
//! it is stopped.

use std::future::Future;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use axum::Router;
use paved_chain::deployment::Deployment;
use paved_chain::reader::Chain;
use paved_chain::rpc::{DEFAULT_TIMEOUT, HttpRpc};
use paved_chain::throttle::{Options as ThrottleOptions, Throttle};
use rusqlite::{Connection, OpenFlags, OptionalExtension};
use tokio::sync::{oneshot, watch};

use crate::api::{self, Api};
use crate::follow::{self, Indexer};
use crate::names;
use crate::store::{self, Store};

/// How the indexer runs: the deployment it follows, the node, the database, the follow loop's options and the API's.
#[derive(Debug, Clone)]
pub struct Setup {
    pub deployment: Deployment,
    /// The node's URL; never logged (it can carry a provider's key).
    pub rpc_url: String,
    pub db: PathBuf,
    /// Every table dropped first (`rebuild`), then followed from the deployment's block.
    pub rebuild: bool,
    pub follow: follow::Options,
    /// The wait between two steps when there is nothing to do, or after a failed step.
    pub poll: Duration,
    pub api: api::Options,
    /// The names' lookup URL when display names are on (`names::names_enabled`), None when off.
    pub names: Option<String>,
}

fn chain(setup: &Setup) -> Result<Chain, String> {
    let rpc = HttpRpc::new(&setup.rpc_url, DEFAULT_TIMEOUT)?;
    let throttle = Throttle::new(ThrottleOptions::new(
        usize::try_from(setup.follow.concurrency).unwrap_or(usize::MAX),
    ));
    Ok(Chain::new(rpc, &setup.deployment.addresses, throttle))
}

/// A rebuild of the same deployment from another block is refused before anything is dropped: a rebuild starts at the
/// contracts' deployment block; another deployment (a redeploy) is what a rebuild is for.
fn check_rebuild(setup: &Setup) -> Result<(), String> {
    if !setup.rebuild || !setup.db.exists() {
        return Ok(());
    }
    let db = Connection::open_with_flags(&setup.db, OpenFlags::SQLITE_OPEN_READ_ONLY).map_err(|e| e.to_string())?;
    let meta = |key: &str| -> Option<String> {
        db.query_row("SELECT value FROM meta WHERE key = ?1", [key], |row| row.get(0))
            .optional()
            .ok()
            .flatten()
    };
    let from = setup.deployment.deployed_block;
    let built_from = meta("from_block").and_then(|n| n.parse::<u64>().ok());
    match built_from {
        Some(built) if meta("deployment").as_deref() == Some(&setup.deployment.addresses.hash()) && built != from => {
            Err(format!(
                "rebuild: this database was built from block {built}, the contracts' deployment block; a rebuild starts there, not at {from}"
            ))
        }
        _ => Ok(()),
    }
}

/// The API's router and the follow loop, which runs until `stop` turns true (an error: the node is of another chain).
pub fn start(
    setup: Setup,
    stop: watch::Receiver<bool>,
) -> Result<(Router, impl Future<Output = Result<(), String>> + Send + 'static), String> {
    check_rebuild(&setup)?;
    let store = Store::open(&setup.db, setup.rebuild).map_err(|e| e.to_string())?;
    if setup.rebuild {
        tracing::info!(from = setup.deployment.deployed_block, "rebuild: the database is empty");
    }
    let config = store::Config {
        addresses: setup.deployment.addresses.clone(),
        from: setup.deployment.deployed_block,
        chain_id: setup.deployment.chain_id.clone(),
    };
    let mut indexer = Indexer::new(chain(&setup)?, store, &config, setup.follow).map_err(|e| e.to_string())?;
    // The API's own connections, read-only (the follow loop is the one writer), one per core: their reads run at once.
    let reader = || Connection::open_with_flags(&setup.db, OpenFlags::SQLITE_OPEN_READ_ONLY).map_err(|e| e.to_string());
    let mut api = Api::new(indexer.serving(), reader()?, &setup.api);
    for _ in 1..std::thread::available_parallelism().map_or(1, usize::from) {
        api = api.with_reader(reader()?);
    }
    // Display names (N1): looked up in the background, cached in the database. Never in the follow loop.
    let resolver = match &setup.names {
        None => None,
        Some(url) => {
            let writer = Connection::open(&setup.db).map_err(|e| e.to_string())?;
            writer.busy_timeout(Duration::from_secs(5)).map_err(|e| e.to_string())?;
            let limits = names::Limits::default();
            let lookup = names::cartridge_lookup(url, Duration::from_millis(limits.timeout))?;
            let resolver = Arc::new(names::Resolver::new(writer, lookup, limits, names::Clocks::default()));
            api = api.with_names(resolver.clone());
            Some(resolver)
        }
    };
    let api = Arc::new(api);
    let router = Router::new().nest("/v1", crate::health()).merge(api::router(api));
    let check = chain(&setup)?;
    // The follow loop holds the store across its awaits (a SQLite connection is not `Sync`): it runs on a thread of its
    // own, built there (only its inputs cross), which also keeps the writer's work off the API's workers. A stop ends it
    // at once, mid-step too: a step dropped at an await holds no open transaction (a block is applied in one, with no
    // await inside).
    let mut stopping = stop.clone();
    let names_stop = stop.clone();
    let follow = move || async move {
        // The node must be the deployment's chain: a file for one chain read from another would index nothing, or the
        // wrong thing.
        loop {
            match check.check_chain_id(&setup.deployment.chain_id).await {
                Ok(()) => break,
                Err(error @ paved_chain::Error::WrongChain { .. }) => return Err(error.to_string()),
                Err(error) => tracing::warn!(%error, "waiting for the node"),
            }
            tokio::time::sleep(setup.poll).await;
        }
        tracing::info!(
            from = setup.deployment.deployed_block,
            depth = ?setup.follow.depth,
            range = setup.follow.range,
            concurrency = setup.follow.concurrency,
            rate = setup.api.rate,
            burst = setup.api.burst,
            names = setup.names.is_some(),
            "following"
        );
        indexer.run(setup.poll, stop).await;
        // Halted: keep answering `halted` until stopped.
        std::future::pending::<()>().await;
        Ok(())
    };
    let (done, outcome) = oneshot::channel();
    std::thread::Builder::new()
        .name("follow".into())
        .spawn(move || {
            let result = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
                Ok(runtime) => runtime.block_on(async {
                    tokio::select! {
                        result = follow() => result,
                        _ = stopping.wait_for(|stop| *stop) => Ok(()),
                    }
                }),
                Err(error) => Err(error.to_string()),
            };
            let _ = done.send(result);
        })
        .map_err(|e| e.to_string())?;
    let follow = async move {
        if let Some(resolver) = resolver {
            tokio::spawn(resolver.run(names_stop));
        }
        outcome.await.unwrap_or_else(|_| Err("the follow loop stopped".into()))
    };
    Ok((router, follow))
}
