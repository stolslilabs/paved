//! `paved-services --role indexer|social|all`: parses the flags, starts the role's services, stops on SIGTERM or SIGINT.

use std::process::ExitCode;

use clap::Parser;
use paved_services::{Args, Config, RPC_URL_ENV, run};
use tokio::signal::unix::{SignalKind, signal};

#[tokio::main]
async fn main() -> ExitCode {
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
