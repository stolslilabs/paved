//! The rate limits' one mechanism (#1231, `social.md` 5.3): a feature declares its limits as `Limit` constants, each on a
//! player or on a client address, as a window (at most `max` in any `period`) or a bucket (`capacity` at once, one more
//! each `refill`). A refusal says when the next try passes (`retry_at`, seconds). The counts are in memory: a restart
//! forgets them, which lets at most one more burst through.

use std::collections::{HashMap, VecDeque};
use std::net::IpAddr;
use std::sync::Mutex;

use paved_protocol::Felt;

/// How a limit counts.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Rule {
    /// At most `max` in any `period_s` seconds (a sliding window: the times of the last `max` are kept).
    Window { max: u32, period_s: u32 },
    /// A bucket of `capacity` tokens, one taken by each use, one put back each `refill_s` seconds.
    Bucket { capacity: u32, refill_s: u32 },
}

/// What a limit is counted on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Subject {
    Player(Felt),
    Address(IpAddr),
}

/// A declared limit: its name (unique, the key of its counts) and its rule.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Limit {
    pub name: &'static str,
    pub rule: Rule,
}

/// A refusal: the time (seconds) the same use would pass.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Exceeded {
    pub retry_at: u64,
}

#[derive(Debug)]
enum Count {
    /// The times of the uses still in the window, oldest first.
    Window(VecDeque<u64>),
    /// The tokens left, and when the last was counted.
    Bucket { tokens: u32, at: u64 },
}

/// Past this many counted keys, the ones back to their full allowance are dropped (they count as unused).
const PRUNE_ABOVE: usize = 10_000;

/// Each limit's counts, by its name and subject, with the rule they were counted under.
type Counts = HashMap<(&'static str, Subject), (Rule, Count)>;

#[derive(Default)]
pub struct Limits {
    counts: Mutex<Counts>,
}

impl Count {
    /// Whether the use passes at `now`; if it does, it is counted.
    fn take(&mut self, rule: Rule, now: u64) -> Result<(), Exceeded> {
        match (self, rule) {
            (Count::Window(times), Rule::Window { max, period_s }) => {
                while times.front().is_some_and(|t| t + u64::from(period_s) <= now) {
                    times.pop_front();
                }
                if times.len() >= max as usize {
                    // The oldest use in the window leaves it at its time + the period (max 0: never).
                    let oldest = times.front().copied().unwrap_or(now);
                    return Err(Exceeded {
                        retry_at: if max == 0 {
                            u64::MAX
                        } else {
                            oldest + u64::from(period_s)
                        },
                    });
                }
                times.push_back(now);
                Ok(())
            }
            (Count::Bucket { tokens, at }, Rule::Bucket { capacity, refill_s }) => {
                let refill = u64::from(refill_s.max(1));
                let earned = (now.saturating_sub(*at) / refill).min(u64::from(capacity)) as u32;
                *tokens = tokens.saturating_add(earned).min(capacity);
                // The time a token was last earned; the next comes `refill` after it.
                *at = if *tokens == capacity {
                    now
                } else {
                    *at + u64::from(earned) * refill
                };
                if *tokens == 0 {
                    return Err(Exceeded {
                        retry_at: if capacity == 0 { u64::MAX } else { *at + refill },
                    });
                }
                *tokens -= 1;
                Ok(())
            }
            // `Limits::check` pairs each count with its own rule.
            (count, rule) => {
                *count = Count::new(rule, now);
                count.take(rule, now)
            }
        }
    }

    fn new(rule: Rule, now: u64) -> Count {
        match rule {
            Rule::Window { max, .. } => Count::Window(VecDeque::with_capacity(max.min(64) as usize)),
            Rule::Bucket { capacity, .. } => Count::Bucket {
                tokens: capacity,
                at: now,
            },
        }
    }

    /// Whether the count is back to its full allowance at `now` (it can be forgotten).
    fn idle(&self, rule: Rule, now: u64) -> bool {
        match (self, rule) {
            (Count::Window(times), Rule::Window { period_s, .. }) => {
                times.back().is_none_or(|t| t + u64::from(period_s) <= now)
            }
            (Count::Bucket { tokens, at }, Rule::Bucket { capacity, refill_s }) => {
                let missing = u64::from(capacity.saturating_sub(*tokens));
                at + missing * u64::from(refill_s.max(1)) <= now
            }
            _ => true,
        }
    }
}

impl Limits {
    /// Counts one use of `limit` by `subject` at `now` (seconds), or refuses it.
    pub fn check(&self, limit: Limit, subject: Subject, now: u64) -> Result<(), Exceeded> {
        // A poisoned lock means a panic mid-count: the counts are kept as they are.
        let mut counts = self.counts.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if counts.len() > PRUNE_ABOVE {
            let before = counts.len();
            counts.retain(|_, (rule, count)| !count.idle(*rule, now));
            tracing::debug!(dropped = before - counts.len(), "limits pruned");
        }
        let (rule, count) = counts
            .entry((limit.name, subject))
            .or_insert_with(|| (limit.rule, Count::new(limit.rule, now)));
        if *rule != limit.rule {
            // A name declared twice with two rules: the count starts again under the new one.
            (*rule, *count) = (limit.rule, Count::new(limit.rule, now));
        }
        count.take(limit.rule, now)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const WORLD: Limit = Limit {
        name: "world",
        rule: Rule::Window { max: 3, period_s: 60 },
    };
    const SEND: Limit = Limit {
        name: "send",
        rule: Rule::Bucket {
            capacity: 2,
            refill_s: 5,
        },
    };

    #[test]
    fn a_window_allows_max_in_any_period_then_says_when() {
        let limits = Limits::default();
        let me = Subject::Player(Felt::ONE);
        for t in [0, 10, 20] {
            assert_eq!(limits.check(WORLD, me, t), Ok(()));
        }
        assert_eq!(limits.check(WORLD, me, 30), Err(Exceeded { retry_at: 60 }));
        assert_eq!(limits.check(WORLD, me, 59), Err(Exceeded { retry_at: 60 }));
        assert_eq!(limits.check(WORLD, me, 60), Ok(()));
        assert_eq!(limits.check(WORLD, me, 61), Err(Exceeded { retry_at: 70 }));
        // Another player, another address, another limit: their own counts.
        assert_eq!(limits.check(WORLD, Subject::Player(Felt::TWO), 61), Ok(()));
        assert_eq!(limits.check(WORLD, Subject::Address([127, 0, 0, 1].into()), 61), Ok(()));
        assert_eq!(limits.check(SEND, me, 61), Ok(()));
    }

    #[test]
    fn a_bucket_allows_its_capacity_then_one_each_refill() {
        let limits = Limits::default();
        let ip = Subject::Address([10, 0, 0, 1].into());
        assert_eq!(limits.check(SEND, ip, 100), Ok(()));
        assert_eq!(limits.check(SEND, ip, 100), Ok(()));
        assert_eq!(limits.check(SEND, ip, 101), Err(Exceeded { retry_at: 105 }));
        assert_eq!(limits.check(SEND, ip, 105), Ok(()));
        assert_eq!(limits.check(SEND, ip, 106), Err(Exceeded { retry_at: 110 }));
        // A long pause fills the bucket to its capacity, not past it.
        assert_eq!(limits.check(SEND, ip, 1_000), Ok(()));
        assert_eq!(limits.check(SEND, ip, 1_000), Ok(()));
        assert_eq!(limits.check(SEND, ip, 1_000), Err(Exceeded { retry_at: 1_005 }));
    }

    #[test]
    fn a_zero_limit_refuses_for_ever() {
        let limits = Limits::default();
        let none = Limit {
            name: "none",
            rule: Rule::Window { max: 0, period_s: 1 },
        };
        assert_eq!(
            limits.check(none, Subject::Player(Felt::ONE), 5),
            Err(Exceeded { retry_at: u64::MAX })
        );
    }

    #[test]
    fn idle_counts_are_dropped_past_the_cap_and_busy_ones_kept() {
        let limits = Limits::default();
        let busy = Subject::Player(Felt::ZERO);
        for t in 0..3 {
            limits.check(WORLD, busy, 1_000 + t).unwrap();
        }
        for n in 0..=PRUNE_ABOVE as u32 {
            limits.check(SEND, Subject::Player(Felt::from(n + 1)), 0).unwrap();
        }
        // Past the cap: the next check drops the idle counts, never a busy one.
        limits
            .check(WORLD, Subject::Player(Felt::from(u32::MAX)), 1_010)
            .unwrap();
        assert!(limits.counts.lock().unwrap().len() < PRUNE_ABOVE);
        assert_eq!(limits.check(WORLD, busy, 1_020), Err(Exceeded { retry_at: 1_060 }));
    }
}
