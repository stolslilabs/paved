//! Per-address rate limiting of the read API (ruling P-43), ported from `@paved/indexer`'s `ratelimit.ts`: a token
//! bucket per client address, `burst` tokens at most, refilled at `rate` a second, one taken by every request (whatever
//! its method: the check comes first). The public indexer sits behind a reverse proxy that may not limit by itself, so
//! the limit is in the process.

use std::collections::{BTreeMap, HashMap};
use std::net::{IpAddr, Ipv4Addr};
use std::time::Instant;

/// Idle time after which an address is forgotten (ms). Forgetting changes nothing while `burst / rate` (the time to
/// refill a bucket) is at most this: the defaults refill in 2 s.
pub const BUCKET_IDLE_TTL_MS: f64 = 10.0 * 60.0 * 1000.0;
/// The most addresses tracked at once; past it the one unused for longest is dropped first.
pub const MAX_TRACKED_ADDRESSES: usize = 10_000;
/// The defaults of `--rate` and `--burst`.
pub const DEFAULT_RATE: f64 = 10.0;
pub const DEFAULT_BURST: f64 = 20.0;

/// Whether a request may go on, or in how many whole seconds a token will be there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    Allowed,
    Refused { retry_after: u64 },
}

struct Bucket {
    tokens: f64,
    at: f64,
    /// Its place in the last-use order.
    used: u64,
}

pub struct RateLimiter {
    rate: f64,
    burst: f64,
    now: Box<dyn Fn() -> f64 + Send + Sync>,
    idle_ttl_ms: f64,
    max_addresses: usize,
    buckets: HashMap<String, Bucket>,
    /// The addresses by last use, the oldest first.
    order: BTreeMap<u64, String>,
    uses: u64,
}

impl RateLimiter {
    /// A limiter on a monotonic clock (a wall-clock step cannot lock anyone out); None when `rate` is 0 or less (no
    /// limit).
    pub fn new(rate: f64, burst: f64) -> Option<RateLimiter> {
        let start = Instant::now();
        (rate > 0.0).then(|| Self::with_clock(rate, burst, move || start.elapsed().as_secs_f64() * 1e3))
    }

    /// A limiter on the clock `now`, in milliseconds (the tests').
    pub fn with_clock(rate: f64, burst: f64, now: impl Fn() -> f64 + Send + Sync + 'static) -> RateLimiter {
        RateLimiter {
            rate,
            burst: burst.max(1.0),
            now: Box::new(now),
            idle_ttl_ms: BUCKET_IDLE_TTL_MS,
            max_addresses: MAX_TRACKED_ADDRESSES,
            buckets: HashMap::new(),
            order: BTreeMap::new(),
            uses: 0,
        }
    }

    /// The memory bounds (the tests' overrides).
    pub fn bounded(self, idle_ttl_ms: f64, max_addresses: usize) -> RateLimiter {
        RateLimiter {
            idle_ttl_ms,
            max_addresses,
            ..self
        }
    }

    /// Addresses currently tracked.
    pub fn size(&self) -> usize {
        self.buckets.len()
    }

    /// Takes one token of `address`'s bucket, or says in whole seconds when one will be there.
    pub fn take(&mut self, address: &str) -> Verdict {
        let now = (self.now)();
        self.forget_idle(now);
        let mut tokens = match self.buckets.remove(address) {
            Some(known) => {
                self.order.remove(&known.used);
                self.burst
                    .min(known.tokens + (now - known.at).max(0.0) / 1000.0 * self.rate)
            }
            None => self.burst,
        };
        let verdict = if tokens >= 1.0 {
            tokens -= 1.0;
            Verdict::Allowed
        } else {
            // Whole seconds, at least 1, rounded up (a float cast saturates).
            Verdict::Refused {
                retry_after: ((1.0 - tokens) / self.rate).ceil().max(1.0) as u64,
            }
        };
        self.uses += 1;
        self.order.insert(self.uses, address.to_owned());
        self.buckets.insert(
            address.to_owned(),
            Bucket {
                tokens,
                at: now,
                used: self.uses,
            },
        );
        // Over the cap: drop the oldest. The address just used is last, so it stays.
        while self.buckets.len() > self.max_addresses {
            let Some((_, oldest)) = self.order.pop_first() else {
                break;
            };
            self.buckets.remove(&oldest);
        }
        verdict
    }

    /// Forgets the addresses idle for the TTL, oldest first, up to the first one still live.
    fn forget_idle(&mut self, now: f64) {
        while let Some(entry) = self.order.first_entry() {
            let live = self
                .buckets
                .get(entry.get())
                .is_some_and(|bucket| now - bucket.at < self.idle_ttl_ms); // also when the clock went back
            if live {
                break;
            }
            let address = entry.remove();
            self.buckets.remove(&address);
        }
    }
}

/// Whether the socket peer is this machine (the reverse proxy next to the process): exactly 127.0.0.1, ::1 and
/// ::ffff:127.0.0.1.
pub fn is_loopback(peer: Option<&str>) -> bool {
    peer.is_some_and(|peer| matches!(peer.to_lowercase().as_str(), "127.0.0.1" | "::1" | "::ffff:127.0.0.1"))
}

/// An address as a key: lowercase, an IPv4-mapped IPv6 address as the IPv4 one.
fn normalized(address: &str) -> String {
    let lower = address.to_lowercase();
    match lower.strip_prefix("::ffff:").map(str::parse::<Ipv4Addr>) {
        Some(Ok(v4)) => v4.to_string(),
        _ => lower,
    }
}

/// The client address a request is counted under. `X-Forwarded-For` (its lines joined by commas) is read only when
/// the socket peer is loopback (the proxy on this machine), and then its RIGHT-most entry, the one the local proxy
/// appended; one that is not an IP address counts under the peer.
pub fn client_address(peer: Option<&str>, forwarded_for: Option<&str>) -> String {
    let socket = normalized(peer.unwrap_or("unknown"));
    let Some(header) = forwarded_for.filter(|_| is_loopback(peer)) else {
        return socket;
    };
    let last = header.rsplit(',').next().unwrap_or_default().trim();
    if last.parse::<IpAddr>().is_ok() {
        normalized(last)
    } else {
        socket
    }
}

/// The tests of `ratelimit.test.ts`, one for one ("the token bucket", "the client address").
#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicI64, Ordering};

    struct Clock(Arc<AtomicI64>);

    impl Clock {
        fn new() -> Self {
            Clock(Arc::new(AtomicI64::new(1_000_000)))
        }
        fn now(&self) -> impl Fn() -> f64 + Send + Sync + 'static {
            let t = self.0.clone();
            move || t.load(Ordering::SeqCst) as f64
        }
        fn advance(&self, ms: i64) {
            self.0.fetch_add(ms, Ordering::SeqCst);
        }
    }

    const fn refused(retry_after: u64) -> Verdict {
        Verdict::Refused { retry_after }
    }

    #[test]
    fn the_burst_is_allowed_then_refused_with_a_wait_then_refilled() {
        let c = Clock::new();
        let mut limiter = RateLimiter::with_clock(2.0, 3.0, c.now());
        for _ in 0..3 {
            assert_eq!(limiter.take("a"), Verdict::Allowed);
        }
        assert_eq!(limiter.take("a"), refused(1));
        c.advance(400); // 0.8 token
        assert_eq!(limiter.take("a"), refused(1));
        c.advance(100); // 1.0 token
        assert_eq!(limiter.take("a"), Verdict::Allowed);
        assert_ne!(limiter.take("a"), Verdict::Allowed);
        c.advance(60_000); // never above the burst
        for _ in 0..3 {
            assert_eq!(limiter.take("a"), Verdict::Allowed);
        }
        assert_ne!(limiter.take("a"), Verdict::Allowed);
    }

    #[test]
    fn retry_after_is_whole_seconds_rounded_up() {
        let c = Clock::new();
        let mut limiter = RateLimiter::with_clock(1.0, 1.0, c.now());
        limiter.take("a");
        assert_eq!(limiter.take("a"), refused(1));
        let mut slow = RateLimiter::with_clock(0.25, 1.0, c.now());
        slow.take("a");
        assert_eq!(slow.take("a"), refused(4));
    }

    #[test]
    fn a_clock_that_goes_back_locks_nobody_out() {
        let c = Clock::new();
        let mut limiter = RateLimiter::with_clock(1.0, 2.0, c.now());
        limiter.take("a");
        limiter.take("a");
        c.advance(-3_600_000); // a step back of an hour
        assert_eq!(limiter.take("a"), refused(1));
        assert_eq!(limiter.size(), 1);
        c.advance(1000); // elapsed counts from the step back, not from the old stamp
        assert_eq!(limiter.take("a"), Verdict::Allowed);
    }

    #[test]
    fn addresses_have_their_own_buckets() {
        let mut limiter = RateLimiter::with_clock(1.0, 1.0, Clock::new().now());
        assert_eq!(limiter.take("a"), Verdict::Allowed);
        assert_eq!(limiter.take("b"), Verdict::Allowed);
        assert_ne!(limiter.take("a"), Verdict::Allowed);
    }

    #[test]
    fn the_cap_holds_the_oldest_address_goes_first() {
        let c = Clock::new();
        let mut limiter = RateLimiter::with_clock(1.0, 1.0, c.now()).bounded(BUCKET_IDLE_TTL_MS, 3);
        for a in ["a", "b", "c"] {
            limiter.take(a);
        }
        limiter.take("a"); // refused, but a is now the most recently used
        limiter.take("d"); // over the cap: b, the oldest, goes
        assert_eq!(limiter.size(), 3);
        assert_eq!(limiter.take("b"), Verdict::Allowed); // forgotten: a fresh bucket
        assert_ne!(limiter.take("a"), Verdict::Allowed); // kept
        for i in 0..1000 {
            limiter.take(&format!("flood-{i}"));
        }
        assert_eq!(limiter.size(), 3);
    }

    #[test]
    fn an_idle_address_is_forgotten_after_the_ttl() {
        let c = Clock::new();
        let mut limiter = RateLimiter::with_clock(1.0, 1.0, c.now()).bounded(5000.0, MAX_TRACKED_ADDRESSES);
        limiter.take("a");
        c.advance(2000);
        limiter.take("b");
        assert_eq!(limiter.size(), 2);
        c.advance(3000); // a idle 5 s, b 3 s
        limiter.take("b");
        assert_eq!(limiter.size(), 1);
    }

    #[test]
    fn rate_0_means_no_limiter() {
        assert!(RateLimiter::new(0.0, 20.0).is_none());
        assert!(RateLimiter::new(1.0, 1.0).is_some());
    }

    #[test]
    fn x_forwarded_for_is_trusted_from_loopback_only() {
        for peer in ["127.0.0.1", "::1", "::ffff:127.0.0.1"] {
            assert_eq!(client_address(Some(peer), Some("203.0.113.7")), "203.0.113.7");
            assert_eq!(client_address(Some(peer), Some("1.1.1.1, 203.0.113.7")), "203.0.113.7");
            // Two header lines arrive joined by commas.
            assert_eq!(client_address(Some(peer), Some("1.1.1.1,2001:db8::1")), "2001:db8::1");
        }
        assert_eq!(client_address(Some("127.0.0.1"), None), "127.0.0.1");
    }

    #[test]
    fn a_spoofed_header_from_a_non_loopback_peer_is_ignored() {
        assert_eq!(
            client_address(Some("198.51.100.9"), Some("203.0.113.7")),
            "198.51.100.9"
        );
        assert_eq!(
            client_address(Some("::ffff:198.51.100.9"), Some("127.0.0.1")),
            "198.51.100.9"
        );
        assert_eq!(client_address(Some("2001:db8::2"), Some("203.0.113.7")), "2001:db8::2");
    }

    #[test]
    fn a_malformed_header_falls_back_to_the_peer() {
        for header in [
            "",
            "garbage",
            "999.1.1.1",
            "1.2.3",
            "203.0.113.7, unknown",
            "203.0.113.7, ",
        ] {
            assert_eq!(client_address(Some("127.0.0.1"), Some(header)), "127.0.0.1", "{header}");
        }
    }

    #[test]
    fn an_ipv4_mapped_address_is_the_ipv4_one() {
        assert_eq!(client_address(Some("::ffff:198.51.100.9"), None), "198.51.100.9");
    }
}
