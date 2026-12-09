//! The indexer (docs/architecture/services.md, section 2): its store (`store`, #1225), its follow loop (`follow`, #1225)
//! and its read API (`api`, `players` and `routes`, #1226; the ranking and the records, `ranking`, `records`, #1228), with
//! the guilds and the key history (`guilds`, `keys`, #1230). `service` runs them together: the binary's `indexer` role.

pub mod api;
mod apply;
pub mod attacks;
pub mod chests;
pub mod colossus;
pub mod decode;
pub mod estate;
pub mod expedition;
pub mod fields;
pub mod follow;
pub mod guild_lists;
pub mod guild_routes;
pub mod guilds;
pub mod joust;
pub mod json;
pub mod keys;
pub mod masterpiece;
pub mod names;
pub mod player_name;
pub mod players;
pub mod puzzle;
pub mod queries;
pub mod quests;
pub mod ranking;
pub mod ratelimit;
pub mod records;
pub mod routes;
pub mod seasons;
pub mod service;
pub mod shop;
pub mod store;
pub mod tournament;
pub mod trial;
pub mod village;

use axum::{Router, http::header, response::IntoResponse, routing::get};

/// `GET /health`, the process's own (no route of the TypeScript API), mounted under `/v1` by `service`.
pub fn health() -> Router {
    Router::new().route("/health", get(healthy))
}

async fn healthy() -> impl IntoResponse {
    (
        [(header::CONTENT_TYPE, "application/json")],
        r#"{"status":"ok","role":"indexer"}"#,
    )
}
