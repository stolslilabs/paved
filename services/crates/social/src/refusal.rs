//! A refusal as the service answers it (`services.md` 5 and 8): `protocol`'s `SocialError`, `{ "code", "detail" }` and
//! `retry_at` after a rate limit, with the HTTP status its code takes. A failure of the service itself is logged here and
//! answered `internal`, with no detail of its cause.

use axum::http::{HeaderValue, StatusCode, header};
use axum::response::{IntoResponse, Response};
use paved_protocol::wire::social::{ErrorCode, SocialError};

use crate::limits::Exceeded;
use crate::store;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Refusal(pub SocialError);

impl Refusal {
    pub fn new(code: ErrorCode, detail: impl Into<String>) -> Refusal {
        Refusal(SocialError {
            code,
            detail: detail.into(),
            retry_at: None,
        })
    }

    /// A rate limit's refusal (`code` the rule's own where it has one, as `too-fast`; `rate-limited` otherwise).
    pub fn limited(code: ErrorCode, exceeded: Exceeded) -> Refusal {
        let mut refusal = Refusal::new(code, "too many requests: try again later");
        refusal.0.retry_at = Some(exceeded.retry_at);
        refusal
    }

    /// The service's own failure, logged with its cause; the answer names none.
    pub fn internal(cause: &dyn std::fmt::Display) -> Refusal {
        tracing::error!(error = %cause, "request failed");
        Refusal::new(ErrorCode::Internal, "the service failed: try again later")
    }
}

impl From<store::Error> for Refusal {
    fn from(e: store::Error) -> Refusal {
        Refusal::internal(&e)
    }
}

/// The HTTP status of a code: the client reads the code, the status is for proxies and logs.
pub fn status(code: &ErrorCode) -> StatusCode {
    match code {
        ErrorCode::Unauthenticated
        | ErrorCode::BadSignature
        | ErrorCode::ChallengeExpired
        | ErrorCode::ChallengeUnknown => StatusCode::UNAUTHORIZED,
        ErrorCode::Invalid | ErrorCode::WrongOrigin | ErrorCode::WrongChain => StatusCode::BAD_REQUEST,
        ErrorCode::NotFound | ErrorCode::UnknownPlayer => StatusCode::NOT_FOUND,
        ErrorCode::RateLimited | ErrorCode::TooFast | ErrorCode::PerMinute => StatusCode::TOO_MANY_REQUESTS,
        ErrorCode::ChainUnavailable => StatusCode::SERVICE_UNAVAILABLE,
        ErrorCode::Internal => StatusCode::INTERNAL_SERVER_ERROR,
        ErrorCode::ChainBehind | ErrorCode::EpochTaken | ErrorCode::EpochStale => StatusCode::CONFLICT,
        ErrorCode::Banned | ErrorCode::Muted => StatusCode::FORBIDDEN,
        // A rule's refusal: the request was understood, the rule says no.
        _ => StatusCode::UNPROCESSABLE_ENTITY,
    }
}

/// A JSON answer.
pub fn json(status: StatusCode, body: String) -> Response {
    let mut response = (status, body).into_response();
    response
        .headers_mut()
        .insert(header::CONTENT_TYPE, HeaderValue::from_static("application/json"));
    response
}

impl IntoResponse for Refusal {
    fn into_response(self) -> Response {
        let status = status(&self.0.code);
        let body = serde_json::to_string(&self.0).unwrap_or_else(|_| r#"{"code":"internal","detail":""}"#.into());
        let mut response = json(status, body);
        if status == StatusCode::UNAUTHORIZED {
            response
                .headers_mut()
                .insert(header::WWW_AUTHENTICATE, HeaderValue::from_static("Bearer"));
        }
        response
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_refusal_is_its_code_and_detail_and_the_status_of_its_code() {
        let response = Refusal::new(ErrorCode::NotFound, "no such route").into_response();
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
        assert_eq!(response.headers()[header::CONTENT_TYPE], "application/json");
        let limited = Refusal::limited(
            ErrorCode::RateLimited,
            Exceeded {
                retry_at: 1_700_000_060,
            },
        );
        assert_eq!(
            serde_json::to_value(&limited.0).unwrap(),
            serde_json::json!({ "code": "rate-limited", "detail": "too many requests: try again later", "retry_at": 1_700_000_060u64 })
        );
        assert_eq!(status(&ErrorCode::Repeat), StatusCode::UNPROCESSABLE_ENTITY);
        let unauthenticated = Refusal::new(ErrorCode::Unauthenticated, "").into_response();
        assert_eq!(unauthenticated.headers()[header::WWW_AUTHENTICATE], "Bearer");
    }
}
