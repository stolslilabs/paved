//! The social service (docs/architecture/services.md, sections 2 and 5): its store, login, the rules, the API and the
//! socket. This crate ships the routes the binary mounts under `/v1`; only `GET /v1/health` until S1 (#1231).

use axum::{Router, http::header, response::IntoResponse, routing::get};

/// The social service's routes, mounted under `/v1` by `paved-services`.
pub fn routes() -> Router {
    Router::new().route("/health", get(health))
}

async fn health() -> impl IntoResponse {
    (
        [(header::CONTENT_TYPE, "application/json")],
        r#"{"status":"ok","role":"social"}"#,
    )
}
