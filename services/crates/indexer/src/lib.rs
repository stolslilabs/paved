//! The indexer (docs/architecture/services.md, section 2): its store (`store`, #1225), its follow loop (`follow`, #1225)
//! and its read API (`api`, #1226). The binary mounts `routes` under `/v1` (only `GET /v1/health`) until it runs the
//! follow loop and serves `api::router`.

pub mod api;
mod apply;
pub mod decode;
pub mod fields;
pub mod follow;
pub mod json;
pub mod player_name;
pub mod players;
pub mod queries;
pub mod quests;
pub mod ratelimit;
pub mod store;

use axum::{Router, http::header, response::IntoResponse, routing::get};

/// The indexer's routes, mounted under `/v1` by `paved-services`.
pub fn routes() -> Router {
    Router::new().route("/health", get(health))
}

async fn health() -> impl IntoResponse {
    (
        [(header::CONTENT_TYPE, "application/json")],
        r#"{"status":"ok","role":"indexer"}"#,
    )
}
