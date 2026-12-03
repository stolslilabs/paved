//! The indexer (docs/architecture/services.md, section 2): its store (`store`, #1225), its follow loop (`follow`, #1225)
//! and its read API. This crate ships the routes the binary mounts under `/v1`; only `GET /v1/health` until I4 (#1226).

pub mod decode;
pub mod follow;
pub mod player_name;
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
