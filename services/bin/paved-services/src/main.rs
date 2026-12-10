//! `paved-services --role indexer|social|all`: parses the flags, starts the role's services, stops on SIGTERM or SIGINT.
//! `paved-services admin ...`: the moderators' command line (`admin`), on the host.

use std::process::ExitCode;
use std::time::{SystemTime, UNIX_EPOCH};

use clap::Parser;
use paved_services::{Args, Config, RPC_URL_ENV, admin, run};
use tokio::signal::unix::{SignalKind, signal};

fn main() -> ExitCode {
    if std::env::args_os().nth(1).is_some_and(|arg| arg == "admin") {
        let mut admin = admin::Admin::parse_from(std::env::args_os().skip(1));
        admin.rpc_url = std::env::var(RPC_URL_ENV).ok();
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs());
        return match admin::run(admin, now, &mut std::io::stdout().lock()) {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("paved-services admin: {e}");
                ExitCode::FAILURE
            }
        };
    }
    serve()
}

#[tokio::main]
async fn serve() -> ExitCode {
    tracing_subscriber::fmt().with_writer(std::io::stderr).init();
    let args = Args::parse();
    let config = match Config::new(&args, std::env::var(RPC_URL_ENV).ok()) {
        Ok(config) => config,
        Err(e) => {
            eprintln!("paved-services: {e}");
            return ExitCode::from(2);
        }
    };
    let setups = config
        .indexer_setup()
        .and_then(|indexer| Ok((indexer, config.social_setup()?)));
    let (indexer, login) = match setups {
        Ok(setups) => setups,
        Err(e) => {
            eprintln!("paved-services: {e}");
            return ExitCode::from(2);
        }
    };
    let mut term = match signal(SignalKind::terminate()) {
        Ok(term) => term,
        Err(e) => {
            eprintln!("paved-services: cannot listen for SIGTERM: {e}");
            return ExitCode::FAILURE;
        }
    };
    let shutdown = async move {
        tokio::select! {
            _ = term.recv() => tracing::info!("SIGTERM: stopping"),
            _ = tokio::signal::ctrl_c() => tracing::info!("SIGINT: stopping"),
        }
    };
    match run(config, indexer, login, shutdown).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("paved-services: {e}");
            ExitCode::FAILURE
        }
    }
}
