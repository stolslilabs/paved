//! The node's rate limits. Every read goes through one Throttle: at most `limit` calls in flight, a call the node answers
//! as rate limited (`Error::RateLimited`) waited out and sent again. These are reads only: a retry never changes an
//! answer, and a rate limit never becomes a wrong answer or a skipped block; after `attempts` refusals in a row the error
//! is returned, and the caller's step fails.
//!
//! The wait: `base_wait` doubled at each attempt, or the answer's Retry-After when it asks longer; at most `max_wait`
//! either way (a Retry-After of 0, or a date past, still waits the backoff). Every caller waits it, not only the refused
//! one, so a burst of refusals never loops hot.
//! The limit: halved (at least 1) at each refusal, and raised back by one after `limit` successes in a row, up to `max`.

use std::future::Future;
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use tokio::sync::Notify;
use tokio::time::Instant;

use crate::Error;

/// The reads in flight at most, by default (`--concurrency`).
pub const DEFAULT_CONCURRENCY: usize = 8;
/// The longest wait, whatever Retry-After asks.
pub const MAX_WAIT: Duration = Duration::from_secs(30);
/// The first wait, and the least, whatever Retry-After asks.
pub const BASE_WAIT: Duration = Duration::from_millis(500);
/// Refusals in a row before a call fails.
pub const ATTEMPTS: u32 = 8;

#[derive(Debug, Clone, Copy)]
pub struct Options {
    /// The most calls in flight (at least 1).
    pub max: usize,
    pub attempts: u32,
    pub base_wait: Duration,
    pub max_wait: Duration,
}

impl Options {
    pub fn new(max: usize) -> Self {
        Options {
            max,
            attempts: ATTEMPTS,
            base_wait: BASE_WAIT,
            max_wait: MAX_WAIT,
        }
    }
}

#[derive(Debug)]
struct State {
    limit: usize,
    in_flight: usize,
    successes: usize,
    resume_at: Option<Instant>,
    refusals: u64,
}

#[derive(Debug)]
pub struct Throttle {
    options: Options,
    state: Mutex<State>,
    freed: Notify,
}

/// A place in flight; dropping it lets the next caller in.
struct Permit<'a>(&'a Throttle);

impl Drop for Permit<'_> {
    fn drop(&mut self) {
        self.0.state().in_flight -= 1;
        self.0.freed.notify_one();
    }
}

impl Throttle {
    pub fn new(options: Options) -> Self {
        let options = Options {
            max: options.max.max(1),
            attempts: options.attempts.max(1),
            ..options
        };
        let state = State {
            limit: options.max,
            in_flight: 0,
            successes: 0,
            resume_at: None,
            refusals: 0,
        };
        Throttle {
            options,
            state: Mutex::new(state),
            freed: Notify::new(),
        }
    }

    /// The calls allowed in flight now: `max`, lowered by refusals.
    pub fn limit(&self) -> usize {
        self.state().limit
    }

    /// Rate-limit answers seen.
    pub fn refusals(&self) -> u64 {
        self.state().refusals
    }

    pub fn max(&self) -> usize {
        self.options.max
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Runs `call` within the limit, again after each rate-limit answer.
    pub async fn run<T, F, Fut>(&self, mut call: F) -> Result<T, Error>
    where
        F: FnMut() -> Fut,
        Fut: Future<Output = Result<T, Error>>,
    {
        let mut attempt = 1;
        loop {
            let permit = self.acquire().await;
            let outcome = call().await;
            let wait = match outcome {
                Ok(value) => {
                    self.succeeded();
                    return Ok(value);
                }
                Err(Error::RateLimited { retry_after, .. }) if attempt < self.options.attempts => {
                    self.refused(retry_after, attempt)
                }
                Err(error @ Error::RateLimited { retry_after, .. }) => {
                    self.refused(retry_after, attempt);
                    return Err(error);
                }
                Err(error) => return Err(error),
            };
            drop(permit);
            tokio::time::sleep(wait).await;
            attempt += 1;
        }
    }

    async fn acquire(&self) -> Permit<'_> {
        loop {
            let freed = self.freed.notified();
            tokio::pin!(freed);
            freed.as_mut().enable();
            let pause = {
                let mut state = self.state();
                match state.resume_at.filter(|at| *at > Instant::now()) {
                    Some(at) => Some(at),
                    None if state.in_flight < state.limit => {
                        state.in_flight += 1;
                        return Permit(self);
                    }
                    None => None,
                }
            };
            match pause {
                Some(at) => tokio::time::sleep_until(at).await,
                None => freed.await,
            }
        }
    }

    fn succeeded(&self) {
        let mut state = self.state();
        if state.limit >= self.options.max {
            return;
        }
        state.successes += 1;
        if state.successes >= state.limit {
            state.successes = 0;
            state.limit += 1;
            drop(state);
            self.freed.notify_waiters();
        }
    }

    /// Counts a refusal, lowers the limit, and returns the wait before the next attempt (every caller waits it).
    fn refused(&self, retry_after: Option<Duration>, attempt: u32) -> Duration {
        let backoff = self.options.base_wait.saturating_mul(1 << (attempt - 1).min(20));
        let wait = backoff.max(retry_after.unwrap_or_default()).min(self.options.max_wait);
        let mut state = self.state();
        state.refusals += 1;
        state.successes = 0;
        let resume = Instant::now() + wait;
        state.resume_at = Some(state.resume_at.map_or(resume, |at| at.max(resume)));
        let lowered = (state.limit / 2).max(1);
        if lowered < state.limit {
            tracing::info!("rate limited: {lowered} reads in flight at most (was {})", state.limit);
        }
        state.limit = lowered;
        wait
    }
}
