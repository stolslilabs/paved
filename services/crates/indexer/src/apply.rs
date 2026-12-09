//! The application of each indexed event to the read tables (#1225), ported from `@paved/indexer`'s `store.ts` (`apply`'s
//! switch): the rows each event writes and the checks it must pass first. A check that fails is a halt (what the store
//! holds is not the chain's): a duplicate never merges, an end needs its start, a running value (cobbles, credits, XP) is
//! the chain's own, the wiring is the deployment file's. The halt reasons are the TypeScript store's, word for word.

use paved_chain::Source;
use paved_chain::events::Indexed;
use paved_chain::reader::{Header, RawEvent};
use rusqlite::{OptionalExtension, Params, Transaction, named_params, params};
use serde_json::Value;

use crate::decode::SKIN_PLANS;
use crate::fields::{Fields, padded};
use crate::player_name::name_key;
use crate::store::{Error, Result};

/// The mode of Challenge's games (`events.ts`'s `MODE`).
const CHALLENGE_MODE: u64 = 1;
/// `'SKIN'`, the reason of a skin's `CobblesSpent` (`skin.cairo`, `SKIN_REASON`), as stored.
const SKIN_REASON: &str = "0x534b494e";

fn halt<T>(reason: String) -> Result<T> {
    Err(Error::Halt(reason))
}

fn exists<P: Params>(tx: &Transaction<'_>, sql: &str, params: P) -> Result<bool> {
    Ok(tx
        .prepare_cached(sql)?
        .query_row(params, |_| Ok(()))
        .optional()?
        .is_some())
}

fn number(value: u64) -> i64 {
    i64::try_from(value).unwrap_or(i64::MAX)
}

/// What a `CobblesClaimed` of each kind pays for.
fn claim_subject(kind: u64) -> &'static str {
    match kind {
        1 => "quest",
        2 => "achievement",
        3 => "story star",
        4 => "league",
        5 => "season",
        6 => "village reward",
        _ => "undefined",
    }
}

/// The player's running balance of cobbles (`chests::balance`), 0 before any.
fn cobble_balance(tx: &Transaction<'_>, player: &str) -> Result<i128> {
    Ok(i128::from(crate::chests::balance(tx, player, i64::MAX)?))
}

/// The player's credits: the last row of its claims and spends, 0 before any.
fn credit_balance(tx: &Transaction<'_>, player: &str) -> Result<i64> {
    let sql = "SELECT credits FROM (
         SELECT block, tx, idx, credits FROM credit_claims WHERE player_id = :p
         UNION ALL SELECT block, tx, idx, credits FROM credit_spends WHERE player_id = :p
       ) ORDER BY block DESC, tx DESC, idx DESC LIMIT 1";
    let found: Option<i64> = tx
        .prepare_cached(sql)?
        .query_row(named_params! { ":p": player }, |row| row.get(0))
        .optional()?;
    Ok(found.unwrap_or(0))
}

/// The first event that names an address creates the player; a later one changes nothing.
fn player(tx: &Transaction<'_>, id: &str, at: i64, time: i64) -> Result<()> {
    tx.prepare_cached("INSERT OR IGNORE INTO players (player_id, created_block, created_time) VALUES (?1, ?2, ?3)")?
        .execute(params![id, at, time])?;
    Ok(())
}

/// Applies `event` (its row in `events` is written already) to the read tables, in the block `block`'s transaction.
pub(crate) fn event(tx: &Transaction<'_>, block: &Header, raw: &RawEvent, event: Indexed) -> Result<()> {
    use Indexed::*;
    let f = Fields::read(event, &raw.keys, &raw.data);
    let (at, time) = (number(block.number), number(block.timestamp));
    let (t, i) = (number(raw.transaction_index), number(raw.event_index));
    let name = event.name();
    let place = format!("in block {at} (transaction {t}, event {i})");
    let run = |sql: &str, values: &[(&str, &dyn rusqlite::ToSql)]| -> Result<()> {
        tx.prepare_cached(sql)?.execute(values)?;
        Ok(())
    };
    match event {
        GameSpawned | GameOver => {
            if raw.source != Source::Challenge {
                return halt(format!("{name} from {} {place}", raw.source.name()));
            }
            let (game, mode, id) = (f.int("game_id"), f.u64("mode"), f.padded("player_id"));
            if mode != CHALLENGE_MODE {
                return halt(format!(
                    "{name} of mode {mode} from challenge {place}: expected mode {CHALLENGE_MODE}"
                ));
            }
            let what = format!("{name} of challenge game {game} {place}");
            let found: Option<(String, i64)> = tx
                .prepare_cached("SELECT player_id, over FROM games WHERE contract = 'challenge' AND game_id = ?1")?
                .query_row([game], |row| Ok((row.get(0)?, row.get(1)?)))
                .optional()?;
            if event == GameSpawned {
                if found.is_some() {
                    return halt(format!("{what}: the game already exists"));
                }
                player(tx, &id, at, time)?;
                run(
                    "INSERT INTO games (contract, game_id, player_id, mode, spawn_day, start_time, price, spawned_block)
                     VALUES ('challenge', :game, :player, :mode, :day, :start, :price, :block)",
                    named_params! { ":game": game, ":player": id, ":mode": f.int("mode"), ":day": f.int("day_id"),
                        ":start": f.int("start_time"), ":price": f.padded("price"), ":block": at },
                )?;
                return Ok(());
            }
            let Some((owner, over)) = found else {
                return halt(format!("{what}: no GameSpawned for it"));
            };
            if over == 1 {
                return halt(format!("{what}: the game is already over"));
            }
            if owner != id {
                return halt(format!("{what}: another player than the one that spawned it"));
            }
            run(
                "UPDATE games SET over = 1, score = :score, day_id = :day, end_time = :end, over_block = :block,
                   over_tx = :tx, over_idx = :idx
                 WHERE contract = 'challenge' AND game_id = :game",
                named_params! { ":score": f.int("score"), ":day": f.int("day_id"), ":end": f.int("end_time"),
                ":block": at, ":tx": t, ":idx": i, ":game": game },
            )
        }
        Transfer => {
            // The mint of a game's token: it follows the game's own spawn in the same block, to its player, once.
            let token = f.inner("token_id", 0);
            let what = format!("Transfer of token {token} {place}");
            let found: Option<(String, i64, Option<i64>)> = tx
                .prepare_cached(
                    "SELECT player_id, spawned_block, token_id FROM games WHERE contract = 'challenge' AND game_id = ?1",
                )?
                .query_row([token], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
                .optional()?;
            let Some((owner, spawned, minted)) = found else {
                return halt(format!("{what}: no challenge game {token}"));
            };
            if minted.is_some() {
                return halt(format!("{what}: the game already has a token"));
            }
            if spawned != at {
                return halt(format!("{what}: minted outside the block of the spawn"));
            }
            if owner != f.padded("to") {
                return halt(format!("{what}: another player than the one that spawned the game"));
            }
            run(
                "UPDATE games SET token_id = :token WHERE contract = 'challenge' AND game_id = :token",
                named_params! { ":token": token },
            )
        }
        QuestDefined => {
            let id = f.int("quest_id");
            if exists(tx, "SELECT 1 FROM quests WHERE quest_id = ?1", [id])? {
                return halt(format!(
                    "QuestDefined of quest {id} {place}: the quest is already defined"
                ));
            }
            run(
                "INSERT INTO quests (quest_id, start_time, end_time, duration, period, tasks, conditions, def_block, def_tx,
                   def_idx, def_time)
                 VALUES (:id, :start, :end, :duration, :period, :tasks, :conditions, :block, :tx, :idx, :time)",
                named_params! { ":id": id, ":start": f.inner("schedule", 0), ":end": f.inner("schedule", 1),
                    ":duration": f.inner("schedule", 2), ":period": f.inner("schedule", 3),
                    ":tasks": f.tasks("tasks").to_string(), ":conditions": f.list("conditions").to_string(),
                    ":block": at, ":tx": t, ":idx": i, ":time": time },
            )
        }
        AchievementDefined => {
            let id = f.int("achievement_id");
            if exists(tx, "SELECT 1 FROM achievements WHERE achievement_id = ?1", [id])? {
                return halt(format!(
                    "AchievementDefined of achievement {id} {place}: the achievement is already defined"
                ));
            }
            run(
                "INSERT INTO achievements (achievement_id, start_time, end_time, tasks, points, def_block, def_tx, def_idx,
                   def_time)
                 VALUES (:id, :start, :end, :tasks, :points, :block, :tx, :idx, :time)",
                named_params! { ":id": id, ":start": f.inner("window", 0), ":end": f.inner("window", 1),
                    ":tasks": f.tasks("tasks").to_string(), ":points": f.int("points"),
                    ":block": at, ":tx": t, ":idx": i, ":time": time },
            )
        }
        QuestRetired | AchievementRetired => {
            let (table, key, id) = if event == QuestRetired {
                ("quests", "quest_id", f.int("quest_id"))
            } else {
                ("achievements", "achievement_id", f.int("achievement_id"))
            };
            let found: Option<Option<i64>> = tx
                .prepare_cached(&format!("SELECT retired_block FROM {table} WHERE {key} = ?1"))?
                .query_row([id], |row| row.get(0))
                .optional()?;
            match found {
                None => return halt(format!("{name} of {id} {place}: it was never defined")),
                Some(Some(_)) => return halt(format!("{name} of {id} {place}: it is already retired")),
                Some(None) => {}
            }
            run(
                &format!(
                    "UPDATE {table} SET retired_block = :block, retired_tx = :tx, retired_idx = :idx, retired_time = :time
                     WHERE {key} = :id"
                ),
                named_params! { ":block": at, ":tx": t, ":idx": i, ":time": time, ":id": id },
            )
        }
        QuestProgressed | AchievementProgressed => {
            let id = f.padded("player_id");
            player(tx, &id, at, time)?;
            let kind = if event == QuestProgressed {
                "quest"
            } else {
                "achievement"
            };
            run(
                "INSERT INTO progress (block, tx, idx, kind, source, player_id, task_id, count, time)
                 VALUES (:block, :tx, :idx, :kind, :source, :player, :task, :count, :time)",
                named_params! { ":block": at, ":tx": t, ":idx": i, ":kind": kind, ":source": raw.source.name(),
                ":player": id, ":task": f.int("task_id"), ":count": f.int("count"), ":time": time },
            )
        }
        QuestCobblesSet | AchievementCobblesSet => {
            // Owner configuration: the amount a claim gives. Set again, the last row wins; 0 removes it.
            let quest = event == QuestCobblesSet;
            let (subject, id, kind) = if quest {
                ("quest", f.int("quest_id"), f.int("kind"))
            } else {
                ("achievement", f.int("achievement_id"), 0)
            };
            run(
                "INSERT INTO cobble_amounts (block, tx, idx, subject, id, cobbles, kind, time)
                 VALUES (:block, :tx, :idx, :subject, :id, :cobbles, :kind, :time)",
                named_params! { ":block": at, ":tx": t, ":idx": i, ":subject": subject, ":id": id,
                ":cobbles": f.int("cobbles"), ":kind": kind, ":time": time },
            )
        }
        CobblesClaimed => {
            let id = f.padded("player_id");
            let (kind, claimed, period) = (f.int("kind"), f.int("id"), f.int("period"));
            let what = format!(
                "CobblesClaimed of {id} ({} {claimed}, period {period}) {place}",
                claim_subject(f.u64("kind"))
            );
            if exists(
                tx,
                "SELECT 1 FROM cobble_claims WHERE player_id = ?1 AND kind = ?2 AND id = ?3 AND period = ?4",
                params![id, kind, claimed, period],
            )? {
                return halt(format!("{what}: already claimed"));
            }
            // The running balance is the chain's own: a sum that differs is a claim the indexer did not see.
            let balance = f.int("balance");
            let expected = cobble_balance(tx, &id)? + i128::from(f.int("cobbles"));
            if expected != i128::from(balance) {
                return halt(format!(
                    "{what}: balance {balance}, the claims before it sum to {expected}"
                ));
            }
            player(tx, &id, at, time)?;
            run(
                "INSERT INTO cobble_claims (block, tx, idx, player_id, kind, id, period, cobbles, balance, time)
                 VALUES (:block, :tx, :idx, :player, :kind, :id, :period, :cobbles, :balance, :time)",
                named_params! { ":block": at, ":tx": t, ":idx": i, ":player": id, ":kind": kind, ":id": claimed,
                ":period": period, ":cobbles": f.int("cobbles"), ":balance": balance, ":time": time },
            )
        }
        CreditClaimed => {
            let id = f.padded("player_id");
            let (kind, period, credits) = (f.int("kind"), f.int("period"), f.int("credits"));
            let unit = if kind == 1 { "day" } else { "week" };
            let what = format!("CreditClaimed of {id} ({unit} {period}) {place}");
            if exists(
                tx,
                "SELECT 1 FROM credit_claims WHERE player_id = ?1 AND kind = ?2 AND period = ?3",
                params![id, kind, period],
            )? {
                return halt(format!("{what}: already claimed"));
            }
            let expected = credit_balance(tx, &id)? + 1;
            if expected != credits {
                return halt(format!(
                    "{what}: credits {credits}, the ledger before it gives {expected}"
                ));
            }
            player(tx, &id, at, time)?;
            run(
                "INSERT INTO credit_claims (block, tx, idx, player_id, kind, period, credits, time)
                 VALUES (:block, :tx, :idx, :player, :kind, :period, :credits, :time)",
                named_params! { ":block": at, ":tx": t, ":idx": i, ":player": id, ":kind": kind, ":period": period,
                ":credits": credits, ":time": time },
            )
        }
        CreditSpent => {
            let id = f.padded("player_id");
            let (game, credits) = (f.int("game_id"), f.int("credits"));
            let what = format!("CreditSpent of {id} on game {game} {place}");
            // Challenge emits GameSpawned (price 0) before it calls Missions.spend_credit, in the same transaction.
            let owner: Option<String> = tx
                .prepare_cached(
                    "SELECT player_id FROM games WHERE contract = 'challenge' AND game_id = ?1 AND price = ?2",
                )?
                .query_row(params![game, padded("0x0")], |row| row.get(0))
                .optional()?;
            let Some(owner) = owner else {
                return halt(format!("{what}: no free game spawned for it"));
            };
            if owner != id {
                return halt(format!("{what}: another player than the one that spawned the game"));
            }
            if exists(tx, "SELECT 1 FROM credit_spends WHERE game_id = ?1", [game])? {
                return halt(format!("{what}: the game already has its credit spent"));
            }
            let expected = credit_balance(tx, &id)? - 1;
            if expected != credits {
                return halt(format!(
                    "{what}: credits {credits}, the ledger before it gives {expected}"
                ));
            }
            run(
                "INSERT INTO credit_spends (block, tx, idx, player_id, game_id, credits, time)
                 VALUES (:block, :tx, :idx, :player, :game, :credits, :time)",
                named_params! { ":block": at, ":tx": t, ":idx": i, ":player": id, ":game": game, ":credits": credits,
                ":time": time },
            )
        }
        PackSet => run(
            // Owner configuration: the last row of a pack id is the pack (a pack is never deleted, `active` stops its sales).
            "INSERT INTO packs (block, tx, idx, pack_id, cobbles, price, active, time)
             VALUES (:block, :tx, :idx, :pack, :cobbles, :price, :active, :time)",
            named_params! { ":block": at, ":tx": t, ":idx": i, ":pack": f.int("pack_id"), ":cobbles": f.int("cobbles"),
            ":price": f.decimal("price"), ":active": f.int("active"), ":time": time },
        ),
        Sold => {
            let id = f.padded("player_id");
            // Every Sold is followed by its PackBought in the same transaction: one still waiting is a pack not seen.
            if pending_sale(tx)?.is_some() {
                return halt(format!("Sold of {id} {place}: an earlier Sold has no PackBought"));
            }
            player(tx, &id, at, time)?;
            run(
                "INSERT INTO sales (block, tx, idx, player_id, price, referrer, referral, burned_quote, burned, margin,
                   supply, vault_paved, time)
                 VALUES (:block, :tx, :idx, :player, :price, :referrer, :referral, :burned_quote, :burned, :margin,
                   :supply, :vault_paved, :time)",
                named_params! { ":block": at, ":tx": t, ":idx": i, ":player": id, ":price": f.decimal("price"),
                ":referrer": f.padded("referrer"), ":referral": f.decimal("referral"),
                ":burned_quote": f.decimal("burned_quote"), ":burned": f.decimal("burned"),
                ":margin": f.decimal("margin"), ":supply": f.decimal("supply"),
                ":vault_paved": f.decimal("vault_paved"), ":time": time },
            )
        }
        PackBought => pack_bought(tx, &f, at, t, i, time, &place),
        SkinPriced => run(
            // Owner configuration: the last row of (theme, plan) is the price in force.
            "INSERT INTO skin_prices (block, tx, idx, theme, plan, cobbles, time)
             VALUES (:block, :tx, :idx, :theme, :plan, :cobbles, :time)",
            named_params! { ":block": at, ":tx": t, ":idx": i, ":theme": f.int("theme"), ":plan": f.int("plan"),
            ":cobbles": f.int("cobbles"), ":time": time },
        ),
        SkinBought => skin_bought(tx, &f, raw.source, at, t, i, time, &place),
        CobblesSpent => {
            let id = f.padded("player_id");
            let (cobbles, balance) = (f.int("cobbles"), f.int("balance"));
            let what = format!("CobblesSpent of {id} ({cobbles} by {}) {place}", f.padded("spender"));
            let expected = cobble_balance(tx, &id)? - i128::from(cobbles);
            if expected != i128::from(balance) {
                return halt(format!(
                    "{what}: balance {balance}, the ledger before it gives {expected}"
                ));
            }
            player(tx, &id, at, time)?;
            run(
                "INSERT INTO cobble_spends (block, tx, idx, player_id, spender, reason, cobbles, balance, time)
                 VALUES (:block, :tx, :idx, :player, :spender, :reason, :cobbles, :balance, :time)",
                named_params! { ":block": at, ":tx": t, ":idx": i, ":player": id, ":spender": f.padded("spender"),
                ":reason": f.padded("reason"), ":cobbles": cobbles, ":balance": balance, ":time": time },
            )
        }
        SkinsActivated => {
            let id = f.padded("player_id");
            // Each theme of the word but the default is a skin the player owns (never lost), whichever batch set it.
            let word = f.bytes("active");
            for plan in 1..=SKIN_PLANS as usize {
                let theme = i64::from(word[32 - plan]);
                if theme != 0
                    && !exists(
                        tx,
                        "SELECT 1 FROM skin_purchases WHERE player_id = ?1 AND theme = ?2 AND plan = ?3",
                        params![id, theme, plan as i64],
                    )?
                {
                    return halt(format!(
                        "SkinsActivated of {id} {place}: theme {theme} for plan {plan}, which the player does not own"
                    ));
                }
            }
            player(tx, &id, at, time)?;
            run(
                "INSERT INTO skin_actives (block, tx, idx, player_id, active, time)
                 VALUES (:block, :tx, :idx, :player, :active, :time)",
                named_params! { ":block": at, ":tx": t, ":idx": i, ":player": id, ":active": f.padded("active"),
                ":time": time },
            )
        }
        AttackOpened | AttackFinished | AttackSkipped => {
            attack(tx, &f, event, at, time, &place)?;
            if event == AttackFinished {
                crate::attacks::finished(tx, &f, [at, t, i, time])?;
            }
            Ok(())
        }
        AttackPlayed => crate::attacks::apply(tx, &f, [at, t, i, time]),
        GuildCreated | GuildSettingsChanged | GuildDisbanded | MemberJoined | MemberLeft | MemberKicked
        | RankChanged | LeaderChanged | RotationClaimed | RotationCancelled => {
            crate::guilds::apply(tx, &f, event, [at, t, i, time], &place)
        }
        CrownsSettled | CrownsSet | CrownsHeld | CrownsReleased | OpponentDrawn | SeasonClosed | SeasonClockSet => {
            crate::guilds::crowns(tx, &f, event, [at, t, i, time])
        }
        XpGained => {
            let id = f.padded("player_id");
            let total = f.int("total");
            // The running total is the chain's own: each credit adds its XP to the last total (0 before the first).
            let last: Option<i64> = tx
                .prepare_cached(
                    "SELECT total FROM xp_gains WHERE player_id = ?1 ORDER BY block DESC, tx DESC, idx DESC LIMIT 1",
                )?
                .query_row([&id], |row| row.get(0))
                .optional()?;
            let expected = last.unwrap_or(0) + f.int("xp");
            if expected != total {
                return halt(format!(
                    "XpGained of {id} {place}: total {total}, the gains before it give {expected}"
                ));
            }
            player(tx, &id, at, time)?;
            run(
                "INSERT INTO xp_gains (block, tx, idx, player_id, source, xp, total, level, time)
                 VALUES (:block, :tx, :idx, :player, :source, :xp, :total, :level, :time)",
                named_params! { ":block": at, ":tx": t, ":idx": i, ":player": id, ":source": f.int("source"),
                ":xp": f.int("xp"), ":total": total, ":level": f.int("level"), ":time": time },
            )
        }
        Purchased | Recorded | Settled | DayClosed => economy(tx, &f, event, at, time, &place),
        Claimed | Collected => {
            // The Vault's USDC claims: a history, nothing to check against. The holder is not a player: it may never play.
            let (account, kind, recipient) = if event == Claimed {
                (f.padded("account"), "claim", None)
            } else {
                (f.padded("holder"), "collect", Some(f.padded("recipient")))
            };
            run(
                "INSERT INTO vault_claims (block, tx, idx, tx_hash, account, kind, recipient, amount, time)
                 VALUES (:block, :tx, :idx, :hash, :account, :kind, :recipient, :amount, :time)",
                named_params! { ":block": at, ":tx": t, ":idx": i, ":hash": padded(&raw.transaction),
                ":account": account, ":kind": kind, ":recipient": recipient, ":amount": f.decimal("amount"),
                ":time": time },
            )
        }
        Founded | TownHallUpgraded | LayoutSlotBought => crate::estate::apply(tx, &f, event, [at, t, i, time]),
        ChestGranted | ChestDropped | ChestOpened | ChestClaimed => {
            crate::chests::apply(tx, &f, event, [at, t, i, time])
        }
        TileBought => crate::shop::apply(tx, &f, [at, t, i, time]),
        LayoutSaved | LayoutActivated => crate::village::apply(tx, &f, event, [at, t, i, time]),
        PuzzleRecorded => crate::puzzle::apply(tx, &f, event, at, time),
        Scored => crate::records::apply(tx, &f, [at, t, i, time]),
        TrialStarted | TrialOver | PuzzlePrizeClaimed => {
            crate::puzzle::apply(tx, &f, event, at, time)?;
            crate::trial::apply(tx, &f, event, at, time)
        }
        TournamentRegistered | TournamentDrawn | TournamentEntered | TournamentRecorded | TournamentClaimed => {
            crate::tournament::apply(tx, &f, event, at)
        }
        JoustRegistered | JoustPaired | JoustEntered | JoustRecorded | JoustSettled | JoustClaimed => {
            crate::joust::apply(tx, &f, event, [at, t, i])
        }
        BagDrawn | ExpeditionDrawn | ExpeditionPlayed | ExpeditionClaimed => {
            crate::expedition::apply(tx, &f, event, [at, t, i])
        }
        DayBagDrawn | MasterpieceOpened | MasterpiecePlayed | MasterpieceClaimed => {
            crate::masterpiece::apply(tx, &f, event, [at, t, i])
        }
        ColossusOpened | BoardRaised | TilePlaced | TierReached | ColossusCompleted | ColossusClaimed => {
            crate::colossus::apply(tx, &f, event, [at, t, i, time])
        }
        OwnerAdded | OwnerRemoved => crate::keys::apply(tx, &f, event, &raw.address, [at, t, i]),
        Renamed => {
            // The player's name from here on (Avatar checked its shape and that no other player holds its key).
            let text = f.text("name");
            let key = name_key(&text).unwrap_or_default();
            run(
                "INSERT INTO renames (block, tx, idx, player_id, name, name_key, cobbles, count, time)
                 VALUES (:block, :tx, :idx, :player, :name, :key, :cobbles, :count, :time)",
                named_params! { ":block": at, ":tx": t, ":idx": i, ":player": f.padded("player_id"), ":name": text,
                ":key": key, ":cobbles": f.int("cobbles"), ":count": f.int("count"), ":time": time },
            )
        }
        EconomySet | CollectionSet => {
            // The wiring against the deployment file: the file alone names the contracts that are read.
            let (what, member) = if event == EconomySet {
                ("Economy", "economy")
            } else {
                ("Collection", "collection")
            };
            let set = f.padded(member);
            let addresses: Option<String> = tx
                .query_row("SELECT value FROM meta WHERE key = 'addresses'", [], |row| row.get(0))
                .optional()?;
            let filed = addresses
                .and_then(|text| serde_json::from_str::<Value>(&text).ok())
                .and_then(|value| value[member].as_str().map(padded));
            let source = raw.source.name();
            match filed {
                None => halt(format!(
                    "{name} {place}: {source} registers the {what} {set}, the deployment file has none"
                )),
                Some(filed) if filed != set => halt(format!(
                    "{name} {place}: {source} registers the {what} {set}, the deployment file has {filed}"
                )),
                Some(_) => Ok(()),
            }
        }
    }
}

/// The latest sale if no PackBought has taken it: only the latest can be one (a Sold is paired in its own transaction, and
/// a second Sold while one waits halts). Its block, transaction, index, player, price and referrer.
type Sale = (i64, i64, i64, String, String, String);

fn pending_sale(tx: &Transaction<'_>) -> Result<Option<Sale>> {
    Ok(tx
        .prepare_cached(
            "SELECT s.block, s.tx, s.idx, s.player_id, s.price, s.referrer
             FROM (SELECT * FROM sales ORDER BY block DESC, tx DESC, idx DESC LIMIT 1) s
             WHERE NOT EXISTS (SELECT 1 FROM pack_purchases p WHERE p.block = s.block AND p.tx = s.tx AND p.sale_idx = s.idx)",
        )?
        .query_row([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?, row.get(5)?)))
        .optional()?)
}

/// A Sold of block `at` that its transaction left without a PackBought (the end-of-block check): its transaction and index.
pub(crate) fn unpaired_sale(tx: &Transaction<'_>, at: i64) -> Result<Option<(i64, i64)>> {
    Ok(tx
        .prepare_cached(
            "SELECT s.tx, s.idx FROM sales s
             WHERE s.block = ?1 AND NOT EXISTS (SELECT 1 FROM pack_purchases p WHERE p.block = s.block AND p.tx = s.tx
               AND p.sale_idx = s.idx)
             ORDER BY s.tx, s.idx LIMIT 1",
        )?
        .query_row([at], |row| Ok((row.get(0)?, row.get(1)?)))
        .optional()?)
}

fn pack_bought(tx: &Transaction<'_>, f: &Fields, at: i64, t: i64, i: i64, time: i64, place: &str) -> Result<()> {
    let id = f.padded("player_id");
    let (pack_id, cobbles, price, referrer) = (
        f.int("pack_id"),
        f.int("cobbles"),
        f.decimal("price"),
        f.padded("referrer"),
    );
    let what = format!("PackBought of {id} (pack {pack_id}) {place}");
    let pack: Option<(i64, String, i64)> = tx
        .prepare_cached(
            "SELECT cobbles, price, active FROM packs WHERE pack_id = ?1 AND block <= ?2
             ORDER BY block DESC, tx DESC, idx DESC LIMIT 1",
        )?
        .query_row([pack_id, at], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
        .optional()?;
    let Some((pack_cobbles, pack_price, active)) = pack else {
        return halt(format!("{what}: the pack was never set"));
    };
    if active == 0 {
        return halt(format!("{what}: the pack is not on sale"));
    }
    if pack_cobbles != cobbles || pack_price != price {
        return halt(format!(
            "{what}: cobbles {cobbles} for {price}, the pack is {pack_cobbles} for {pack_price}"
        ));
    }
    // Its Sold: emitted just before, in the same transaction, for the same player and price.
    let Some((sale_block, sale_tx, sale_idx, sale_player, sale_price, sale_referrer)) = pending_sale(tx)? else {
        return halt(format!("{what}: no Sold before it"));
    };
    if sale_block != at || sale_tx != t || sale_idx > i {
        return halt(format!("{what}: its Sold is not in the same transaction"));
    }
    if sale_player != id {
        return halt(format!("{what}: its Sold is another player's"));
    }
    if sale_price != price {
        return halt(format!("{what}: its Sold is for {sale_price}"));
    }
    if sale_referrer != referrer {
        return halt(format!("{what}: referrer {referrer}, its Sold has {sale_referrer}"));
    }
    // The running balance is the chain's own: claims and purchases both move it.
    let balance = f.int("balance");
    let expected = cobble_balance(tx, &id)? + i128::from(cobbles);
    if expected != i128::from(balance) {
        return halt(format!(
            "{what}: balance {balance}, the ledger before it gives {expected}"
        ));
    }
    tx.prepare_cached(
        "INSERT INTO pack_purchases (block, tx, idx, player_id, pack_id, cobbles, price, referrer, balance, sale_idx, time)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
    )?
    .execute(params![at, t, i, id, pack_id, cobbles, price, referrer, balance, sale_idx, time])?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn skin_bought(
    tx: &Transaction<'_>,
    f: &Fields,
    source: Source,
    at: i64,
    t: i64,
    i: i64,
    time: i64,
    place: &str,
) -> Result<()> {
    let id = f.padded("player_id");
    let (theme, plan, cobbles, balance) = (f.int("theme"), f.int("plan"), f.int("cobbles"), f.int("balance"));
    let what = format!("SkinBought of {id} (theme {theme}, plan {plan}) {place}");
    if exists(
        tx,
        "SELECT 1 FROM skin_purchases WHERE player_id = ?1 AND theme = ?2 AND plan = ?3",
        params![id, theme, plan],
    )? {
        return halt(format!("{what}: already owned"));
    }
    // The contract sells a skin at the price in force, and only one on sale (an id never priced is 0).
    let price: Option<i64> = tx
        .prepare_cached(
            "SELECT cobbles FROM skin_prices WHERE theme = ?1 AND plan = ?2 AND block <= ?3
             ORDER BY block DESC, tx DESC, idx DESC LIMIT 1",
        )?
        .query_row([theme, plan, at], |row| row.get(0))
        .optional()?;
    match price {
        None | Some(0) => return halt(format!("{what}: the skin is not on sale")),
        Some(price) if price != cobbles => {
            return halt(format!("{what}: price {cobbles}, the price in force is {price}"));
        }
        Some(_) => {}
    }
    // Since #1182 Avatar spends through Account, whose `CobblesSpent` (reason 'SKIN') comes before it in its transaction
    // and has moved the balance already; the past Setup spent without one.
    let via_account = source != Source::Setup;
    if via_account
        && !exists(
            tx,
            "SELECT 1 FROM cobble_spends WHERE player_id = ?1 AND block = ?2 AND tx = ?3 AND idx < ?4 AND reason = ?5
               AND cobbles = ?6",
            params![id, at, t, i, padded(SKIN_REASON), cobbles],
        )?
    {
        return halt(format!(
            "{what}: no CobblesSpent 'SKIN' of its price before it in its transaction"
        ));
    }
    let expected = cobble_balance(tx, &id)? - if via_account { 0 } else { i128::from(cobbles) };
    if expected != i128::from(balance) {
        return halt(format!(
            "{what}: balance {balance}, the ledger before it gives {expected}"
        ));
    }
    player(tx, &id, at, time)?;
    tx.prepare_cached(
        "INSERT INTO skin_purchases (block, tx, idx, player_id, theme, plan, cobbles, balance, time)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
    )?
    .execute(params![at, t, i, id, theme, plan, cobbles, balance, time])?;
    Ok(())
}

fn attack(tx: &Transaction<'_>, f: &Fields, event: Indexed, at: i64, time: i64, place: &str) -> Result<()> {
    let (attacker, defender, id) = (f.padded("attacker"), f.padded("defender"), f.int("id"));
    let what = format!("{} of {attacker} (attack {id}) {place}", event.name());
    let found: Option<(i64, String)> = tx
        .prepare_cached("SELECT status, defender FROM pvp_attacks WHERE attacker = ?1 AND id = ?2")?
        .query_row(params![attacker, id], |row| Ok((row.get(0)?, row.get(1)?)))
        .optional()?;
    let open = |npc: i64, offer: i64, target: i64, tiles: i64, status: i64| -> Result<()> {
        player(tx, &attacker, at, time)?;
        tx.prepare_cached(
            "INSERT INTO pvp_attacks (attacker, id, defender, npc, offer, target, tiles, opened_block, opened_time, status)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
        )?
        .execute(params![attacker, id, defender, npc, offer, target, tiles, at, time, status])?;
        Ok(())
    };
    match event {
        Indexed::AttackOpened => {
            if found.is_some() {
                return halt(format!("{what}: the attack is already open"));
            }
            open(f.int("npc"), f.int("offer"), f.int("target"), f.int("tiles"), 1)
        }
        // A skipped opponent opens no attack: its row is written here, at its end.
        Indexed::AttackSkipped => {
            if found.is_some() {
                return halt(format!("{what}: the attack exists"));
            }
            open(0, 0, 0, 0, 4)
        }
        _ => {
            let Some((status, opened_on)) = found else {
                return halt(format!("{what}: no AttackOpened for it"));
            };
            if status != 1 {
                return halt(format!("{what}: the attack is not open"));
            }
            if opened_on != defender {
                return halt(format!("{what}: defender {defender}, opened on {opened_on}"));
            }
            let status = if f.u64("surrendered") == 1 { 3 } else { 2 };
            tx.prepare_cached(
                "UPDATE pvp_attacks SET status = ?1, score = ?2, stars = ?3, gained = ?4, lost = ?5, finished_block = ?6,
                   finished_time = ?7
                 WHERE attacker = ?8 AND id = ?9",
            )?
            .execute(params![
                status,
                f.int("score"),
                f.int("stars"),
                f.int("gained"),
                f.int("lost"),
                at,
                time,
                attacker,
                id
            ])?;
            Ok(())
        }
    }
}

/// Economy's purchases, records, settlements and closed days.
fn economy(tx: &Transaction<'_>, f: &Fields, event: Indexed, at: i64, time: i64, place: &str) -> Result<()> {
    if event == Indexed::DayClosed {
        let day = f.int("day");
        if exists(tx, "SELECT 1 FROM economy_days WHERE day = ?1", [day])? {
            return halt(format!("DayClosed of day {day} {place}: the day is already closed"));
        }
        tx.prepare_cached(
            "INSERT INTO economy_days (day, mean, weight, prior, ema_after, closed_block, closed_time)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        )?
        .execute(params![
            day,
            f.int("mean"),
            f.int("weight"),
            f.int("prior"),
            f.int("ema_after"),
            at,
            time
        ])?;
        return Ok(());
    }
    let game = f.int("game_id");
    let what = format!("{} of game {game} {place}", event.name());
    type Purchase = (String, i64, Option<i64>, Option<i64>, Option<i64>);
    let found: Option<Purchase> = tx
        .prepare_cached(
            "SELECT player_id, day, score, recorded_block, settled_block FROM purchases WHERE game_id = ?1",
        )?
        .query_row([game], |row| {
            Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?))
        })
        .optional()?;
    if event == Indexed::Purchased {
        if found.is_some() {
            return halt(format!("{what}: the game is already purchased"));
        }
        // The buyer is a player from here (the referrer is not: it may never play).
        let id = f.padded("player_id");
        player(tx, &id, at, time)?;
        tx.prepare_cached(
            "INSERT INTO purchases (game_id, player_id, day, stake, price, referrer, referral, burned_quote, burned, margin,
               supply, factor, reference, vault_paved, purchased_block, purchased_time)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16)",
        )?
        .execute(params![
            game,
            id,
            f.int("day"),
            f.int("stake"),
            f.decimal("price"),
            f.padded("referrer"),
            f.decimal("referral"),
            f.decimal("burned_quote"),
            f.decimal("burned"),
            f.decimal("margin"),
            f.decimal("supply"),
            f.int("factor"),
            f.decimal("reference"),
            f.decimal("vault_paved"),
            at,
            time
        ])?;
        return Ok(());
    }
    let Some((owner, day, score, recorded, settled)) = found else {
        return halt(format!("{what}: no Purchased for it"));
    };
    if event == Indexed::Recorded {
        if recorded.is_some() {
            return halt(format!("{what}: the game is already recorded"));
        }
        tx.prepare_cached("UPDATE purchases SET score = ?1, expired = ?2, recorded_block = ?3 WHERE game_id = ?4")?
            .execute(params![f.int("score"), f.int("expired"), at, game])?;
        return Ok(());
    }
    if recorded.is_none() {
        return halt(format!("{what}: the game is not recorded"));
    }
    if settled.is_some() {
        return halt(format!("{what}: the game is already settled"));
    }
    if owner != f.padded("player_id") {
        return halt(format!("{what}: another player than the purchase's"));
    }
    if day != f.int("day") {
        return halt(format!("{what}: another day than the purchase's"));
    }
    if score != Some(f.int("score")) {
        return halt(format!("{what}: another score than the record's"));
    }
    tx.prepare_cached("UPDATE purchases SET threshold = ?1, reward = ?2, settled_block = ?3 WHERE game_id = ?4")?
        .execute(params![f.int("threshold"), f.decimal("reward"), at, game])?;
    Ok(())
}
