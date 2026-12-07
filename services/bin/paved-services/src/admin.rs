//! `paved-services admin ...`: the moderators' command line (S6, #1236 part 1; `social.md` 5.2), run on the host, on the
//! social service's database file, never over the network. It lists and shows the reports, handles them, deletes a
//! message, mutes an account in the World or bans an address (and lifts either), manages the World's word list and
//! reads the moderation log. Each action is logged with its moderator (`--moderator`). Its answers are JSON, one value a
//! line. The running service reads the changes from the same file: a ban's sessions end at their next request, a mute
//! and the word list hold from the next message; a World deletion is numbered as the World's event, which the open
//! sockets read from the file within a few seconds (before the next event at the latest) and a resume replays.

use std::io::Write;
use std::path::PathBuf;

use clap::{Parser, Subcommand};
use paved_protocol::Felt;
use paved_social::moderation::{self, BAN, MUTE, Moderator, Outcome};
use paved_social::store::{self, Store};
use serde_json::Value;

#[derive(Debug, Parser)]
#[command(
    name = "paved-services admin",
    bin_name = "paved-services admin",
    about = "The moderators' tools: the social service's database file, on the host"
)]
pub struct Admin {
    /// The social service's database file (it must exist: the service creates it).
    #[arg(long, env = "PAVED_SOCIAL_DB")]
    pub social_db: PathBuf,
    /// Who acts: kept with each action in the moderation log (required by the actions, not by the reads).
    #[arg(long, env = "PAVED_MODERATOR")]
    pub moderator: Option<String>,
    #[command(subcommand)]
    pub command: Command,
}

#[derive(Debug, Subcommand)]
pub enum Command {
    /// The open reports, the oldest first (`--all`: the handled ones too).
    Reports {
        #[arg(long)]
        all: bool,
    },
    /// One report: a World message's original signed text, its signature and the messages around it; a guild's or a
    /// private conversation's revealed messages, proved, and nothing else.
    Report { id: i64 },
    /// Marks a report handled.
    Handle {
        id: i64,
        #[arg(long)]
        note: Option<String>,
    },
    /// Deletes a message (`world`, `guild:<id>` or `dm:<a>:<b>`, and its id): its readers see "Message deleted".
    Delete {
        conversation: String,
        message: i64,
        /// The report this answers, for the log.
        #[arg(long)]
        report: Option<i64>,
    },
    /// Mutes an account in the World for a time (`--for 30m`, `12h`, `7d`, or seconds).
    Mute {
        address: String,
        #[arg(long = "for", value_parser = duration)]
        duration: u64,
        #[arg(long)]
        reason: Option<String>,
    },
    /// Lifts an account's World mute.
    Unmute {
        address: String,
        #[arg(long)]
        reason: Option<String>,
    },
    /// Bans an address from the service: its sessions end, its logins are refused (`--for`: until then; none: no end).
    Ban {
        address: String,
        #[arg(long = "for", value_parser = duration)]
        duration: Option<u64>,
        #[arg(long)]
        reason: Option<String>,
    },
    /// Lifts an address's ban.
    Unban {
        address: String,
        #[arg(long)]
        reason: Option<String>,
    },
    /// The World's word list: `list` (the default), `add <word>`, `remove <word>`.
    Words {
        #[command(subcommand)]
        action: Option<Words>,
    },
    /// The moderation log, its latest entries, oldest first.
    Log {
        #[arg(long, default_value_t = 50)]
        limit: u32,
    },
}

#[derive(Debug, Subcommand)]
pub enum Words {
    List,
    Add { word: String },
    Remove { word: String },
}

/// A duration: a number of seconds, or of minutes, hours or days with `m`, `h` or `d` (`s` for seconds).
fn duration(text: &str) -> Result<u64, String> {
    let (number, unit) = match text.char_indices().last() {
        Some((at, c)) if c.is_ascii_alphabetic() => (&text[..at], c),
        _ => (text, 's'),
    };
    let factor = match unit {
        's' => 1,
        'm' => 60,
        'h' => 3_600,
        'd' => 86_400,
        _ => return Err("a duration: seconds, or a number with m, h or d".into()),
    };
    match number.parse::<u64>().ok().and_then(|n| n.checked_mul(factor)) {
        Some(seconds) if seconds > 0 => Ok(seconds),
        _ => Err("a duration of at least 1 second: seconds, or a number with m, h or d".into()),
    }
}

fn address(text: &str) -> Result<Felt, String> {
    Felt::from_hex(text).map_err(|_| format!("{text:?} is not an address (0x and hexadecimal digits)"))
}

/// Runs `admin` at `now`, its answers written to `out`: `Err` for a refusal (nothing written to the file then).
pub fn run(admin: Admin, now: u64, out: &mut dyn Write) -> Result<(), String> {
    if !admin.social_db.is_file() {
        return Err(format!("no database at {}", admin.social_db.display()));
    }
    let store = Store::open(&admin.social_db).map_err(|e| e.to_string())?;
    let failed = |e: store::Error| e.to_string();
    let moderator = || Moderator::new(&store, admin.moderator.as_deref().unwrap_or_default(), now);
    let mut print = |values: Vec<Value>| {
        values
            .iter()
            .try_for_each(|value| writeln!(out, "{value}"))
            .map_err(|e| e.to_string())
    };
    let outcome: Outcome = match admin.command {
        Command::Reports { all } => return print(moderation::reports(&store, all).map_err(failed)?),
        Command::Report { id } => moderation::report(&store, id).map_err(failed)?,
        Command::Log { limit } => return print(moderation::log(&store, limit).map_err(failed)?),
        Command::Words {
            action: None | Some(Words::List),
        } => {
            let words = store.read(|db| Ok(moderation::words(db)?)).map_err(failed)?;
            return print(words.into_iter().map(Value::String).collect());
        }
        Command::Words {
            action: Some(Words::Add { word }),
        } => moderator()?.add_word(&word).map_err(failed)?,
        Command::Words {
            action: Some(Words::Remove { word }),
        } => moderator()?.remove_word(&word).map_err(failed)?,
        Command::Handle { id, note } => moderator()?.handle(id, note.as_deref()).map_err(failed)?,
        Command::Delete {
            conversation,
            message,
            report,
        } => moderator()?.delete(&conversation, message, report).map_err(failed)?,
        Command::Mute {
            address: a,
            duration,
            reason,
        } => {
            let until = now.checked_add(duration);
            moderator()?
                .sanction(address(&a)?, MUTE, until, reason.as_deref())
                .map_err(failed)?
        }
        Command::Ban {
            address: a,
            duration,
            reason,
        } => {
            let until = duration.and_then(|d| now.checked_add(d));
            moderator()?
                .sanction(address(&a)?, BAN, until, reason.as_deref())
                .map_err(failed)?
        }
        Command::Unmute { address: a, reason } => moderator()?
            .lift(address(&a)?, MUTE, reason.as_deref())
            .map_err(failed)?,
        Command::Unban { address: a, reason } => moderator()?
            .lift(address(&a)?, BAN, reason.as_deref())
            .map_err(failed)?,
    };
    print(vec![outcome?])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_duration_is_seconds_or_a_number_with_its_unit() {
        assert_eq!(duration("90"), Ok(90));
        assert_eq!(duration("90s"), Ok(90));
        assert_eq!(duration("30m"), Ok(1_800));
        assert_eq!(duration("12h"), Ok(43_200));
        assert_eq!(duration("7d"), Ok(604_800));
        for wrong in ["", "0", "0d", "d", "7w", "-1h", "1.5h", "99999999999999999999d"] {
            assert!(duration(wrong).is_err(), "{wrong}");
        }
    }
}
