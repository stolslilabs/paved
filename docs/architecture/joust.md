# The Joust (client)

The weekly allegiance event, from the design proposal of 2026-11-09: an allegiance against an allegiance over a weekend. This note
says what the client runs today, and how the contracts run it ("On chain", #1196). The client's event is the mock ledger's
(`VITE_DATA_SOURCE=mock`), and on `chain` Play shows no Joust card: no client reads the contract yet.

## The calendar

One joust every week (the owner's ask of 2026-11-10, in place of the proposal's two a season): a new one starts when one ends.

| When (UTC) | What |
|---|---|
| Monday 00:00 to Thursday 24:00 | Registration, by an Officer or the Leader. Last week's result is shown, its Cobbles claimed. |
| Friday 00:00 | The draw: the registered allegiances are paired inside bands of 100 rating points. |
| Friday 00:00 to Sunday 24:00 | The joust: each member plays up to 3 games; their best counts. |

Roads and cities are doubled in turn, a week each.

## The rules (`packages/game-core/src/joust.ts`)

- A game is a Training game's 38 tiles on the day's deck (every jouster's cards the same that day, each in an order of their own), with
  the week's boost (`EngineConfig.boost`): `roads`, a road scores on the city's base; `cities`, a city scores double.
- An allegiance's score is the sum of its 10 best jousters' bests. A tie goes to the 11th best, then to the jousters who played. A
  total of zero is a loss.
- Rating: an Elo from 1,000, K 32. A bye moves no rating and pays as a win.
- Rewards: 50 Cobbles to each jouster who played on the winning side, 15 on the other. No XP, no chest.
- A member who joined after Friday 00:00 does not joust that week; a player jousts for one allegiance a week.

## Where it lives

- Rules: `packages/game-core/src/joust.ts`; the boost in `engine/game.ts` and `sessions/seeded-challenge.ts`.
- Source and hooks: `packages/app/src/data/joust-source.ts`, `joust.ts`. A game's session is the Puzzle's (`useSeededSession`).
- Mock: `packages/app/src/data/mock/joust.ts` (pure), run by `MockLedger` (`joust*` methods), given by `mockJoust`. The seeded
  allegiances register by themselves and their members' games are drawn; every week since the mock's first is played again at each
  read.
- Pages: `/play/joust` (a view of Play's drawer; `?view=top`, `?view=ranking`), `/joust/:gameId`, `/joust/:gameId/over`.
- Scenes: `scenes/joust-scene.tsx`, `containers/joust-end.tsx`, the card in `containers/play-modes.tsx`.

## Not done

- The client's chain source: none. The Rust indexer reads the Joust (#1229, part 3: `services.md`, I7). The contracts are built
  (`Guild`, #1196, "On chain" below).
- Seasons: the ratings are never pulled back toward 1,000, and the ranking has no season. Holidays and the Conquest move nothing.
- The Joust tab of Ranking: the ranking is a view of the Joust (`/play/joust?view=ranking`).
- The opponent's reveal as its own screen: the match card shows the opponent and the expected result.
- The card's icon (the crossed banners): the card shows the two allegiances' emblems; its scene is the proposal's hero image.

## On chain (#1196)

`Guild` (`contracts/src/systems/guild.cairo`) holds the Joust beside the guilds: `JoustComponent` (`components/joust.cairo`) its
state and entry points, `contracts/src/joust/` its pure rules (`rules.cairo`) and slots (`packing.cairo`), its calendar
`SchedulableComponent` (kind 1: registration the period's phase 0, the joust its phase 1). It is the organiser of `Trial`'s Joust
games (`Organiser` port, context kind 2, period the week, sub the day of the week the game is played on): `Trial` plays the games,
the Joust admits and records them. It reads a member's guild, rank and joining time from `Roster` locally (`GuildComponent`, no
call).

### Nothing walks the guilds or the members

The mock replays every week when it is read. On chain no transaction may cost more with more guilds or more members: no list is
stored that is ever walked, a guild's score is kept as its games end, and a guild's opponent is computed from its index.

1. **`register(guild)`** (the registration phase of an open week; an Officer or the Leader of that guild, read from `Roster`): the
   guild's band, its rating's hundreds clamped to the 32 bands (`band_of`), and its index there (a counter per week and band, and
   the band's bit in the week's felt when it is the band's first); the registration's guild under `(week, band, index)`, the
   guild's week (`Team`), the guild's last registration (`Standing`). Refused once the week is paired (a calendar with no phase
   would keep registration open all week), and while the guild's last joust is paired and not settled (`'Joust: last joust not
   settled'`): a rating moves only by a settlement of the guild's own joust, so the band read at registration is the rating's
   when the pairing uses it. The client sends `settle(last week, guild)` first when it is not.
2. **`pair(week)`** (from the joust's opening to the week's end, anyone, once, in a transaction of its own, as the Tournament's draw: `Drawable`
   takes only the first VRF consume of a transaction): the week's VRF word, then the week's felt (its bands with a guild, and the
   week's start, opening and end, which the games, the settlements and the claims read, never the calendar; the end is the
   calendar's open window's when it has one, `window_days`, else the period's: `joust_times`), and for each band with
   a guild its draw (`draw_bands`), one felt (`BandDraw`): its count; its shuffle, the Tournament's (`tournament::rules::shuffle`,
   seeded by Poseidon(word, band)), and the shuffle's inverse mod the count (`inverse`, the extended Euclid: at most 48 steps for a
   `u32`); whether a guild was carried into it and which (band, index); and the opponent of the guild it carries out, found in the
   next band below with a guild (none: a bye). The client sends it (with `request_random(Guild, Source::Salt(pair_salt(week)))`
   first) before the week's first game when `joust_week(week).paired` is false. A week nobody paired before its end never
   happened: no game could start in it (4), it can no longer be paired, nothing of it is settled, and its guilds register again
   with their ratings unmoved (1). So a later change of the calendar, which may drop the schedule that numbered an old week,
   never blocks a guild.
3. **The opponent** (`opponent`): a band's pool is the guild carried from above, if any, then the band's guilds in the shuffle's
   order: the guild of index `i` stands at `carried + (a * i + c) mod n`. The pool is paired two by two; an odd pool's last is
   carried down, where it meets that band's first; the last one carried gets a bye. So a guild's opponent is its neighbour in the
   pool (the guild at a slot is the inverse shuffle of the slot: `index_at`), the carried guild (stored), or the guild it is carried
   to (stored): one read of the band's draw and one of the registration's guild. This is `joust.ts`'s `joustPairs` (the bands from
   the highest, the carry, the bye) with the band's shuffle the contract's: game-core's `joustDraw` deals each band in that order
   and the fixture checks every guild's opponent against it.
   - **The bound**: 32 bands of 100 points, 0 to 3,199, a rating under 0 in band 0, one of 3,100 or more in band 31. A pairing
     reads the 32 bits of the week's felt and one counter per band with a guild, and writes one felt per band with a guild: at most
     32 of each, whatever the number of guilds. game-core's `joustBandOf` now clamps the same way (`JOUST_BANDS`); before, a band
     had no bound. A rating reaches neither end in practice (from 1,000, at most +32 a week).
4. **`enter`** (`Organiser`, from `Trial`'s start of a Joust game): the week paired, now in the joust (from its opening to its end)
   and on the context's day (`sub`, the day in the week: the day's deck); the player's guild and joining time (`Roster`), joined
   before the joust opened; the guild registered; the player's week (`Jouster`, one felt): the same guild as their earlier games
   of the week, no game open, fewer than 3. A first game gives the member their number in the guild's week (from 1, written in the
   guild's week): what the top ten names them by. Returns the week's end: a game ended after it is never recorded (`Trial`).
5. **`record`** (`Organiser`, from `Trial`'s end of that game before the week's end): the game closed; a first game or a better
   best ranks the member (`rank`): the guild's top ten, sorted, in two felts (`Ranks`: five places of 40 bits each, a score and
   the member's number), its total, its 11th best and the members who played in the guild's week. One insertion in a list of ten;
   a member out of the ten has a best at or under the 11th, so the 11th needs no identity: when a member enters a full ten, the
   10th becomes the 11th; when a member stays out, the 11th rises to their best. It never reverts for `Trial` (C1's rule): a
   result that matches no open game is ignored.
6. **`settle(week, guild)`** (anyone, once the week is over): the guild's opponent (3), both guilds' stored scores compared
   (`outcome`: the higher total, then the 11th, then the members who played; a total of zero loses whatever the other side did),
   both outcomes and both ratings written, once a pair (`'Joust: settled'` for either side after). A bye wins and moves no rating.
7. **`claim(week)`**: a member who finished a game in the week (`Jouster.scored`), once, their guild's joust settled: 50 Cobbles on
   a win or a bye, 15 otherwise (a draw too, as the mock pays), by one call (`Purse`, `Account`, which must allow `Guild` as a
   reporter). Paid by the guild their games were for, whatever their guild now.

### The rating, in integers

The Elo's change, `round(32 * (result - 1 / (1 + 10^((theirs - own) / 400))))`, depends only on the difference `theirs - own`, and a
loss's and a draw's are a win's less 32 and less 16 (a whole shift commutes with `Math.round`; the fixture checks it). A win's is a
step function of the difference from 0 to 32: 32 thresholds (`rules::threshold`, -719 to 720) found by game-core's own rounding over
every difference, searched in six steps. No exponent, no division on chain. A rating is an `i32` (its slot biased by 2^31), as
game-core's has no floor. **Open point 1** (the rounding) is settled by its default: game-core's rounding, reproduced exactly by
the table (every difference from -1,000 to 1,000, and 60 pairs of ratings in every band, against `joustRatingChange`); game-core's
rule does not change.

### Constant cost

Every entry point reads and writes a fixed number of slots; its loops are bounded by the 32 bands, the ten places of a top ten, the
six steps of the table's search, the 48 steps of an inverse or the 64 tries of a shuffle.

| Entry point | Reads | Writes | Calls | L2 gas, test |
|---|---|---|---|---:|
| `register`, the band's first | the calendar, the member (`Roster`), the guild's standing, its last week and that week's felt (when any), the week, the band's counter | 5 | none | 1,396,781 |
| `pair`, 32 bands of 3 | the calendar, the week, 32 counters | the week, 32 draws | the VRF | 18,787,571 |
| `enter`, a member's first game | the week, the member, the guild's week, the member's week | 2 | none | 1,169,478 |
| `record`, entering a full top ten | the member's week, the guild's week, its top ten (2) | 4 | none | 2,638,770 |
| `settle`, a pair | the week, both guilds' weeks and standings, the band's draw, the opponent's registration | 4 | none | 1,858,290 |
| `claim` | the member's week, the guild's week | 1 | 1 (`Account.credit`) | 903,000 |

Measured by `contracts/tests/gas.cairo` j1 to j6, the VRF and the credit to stand-ins (`FixedVrfProvider`, `PurseMock`): the figure
is the Joust's own and one call. Calls (the plan's budget): register 0, a game's start 1 and its end 1 (`Trial` to `Guild`), settle
0, claim 1. The pairing's figure is its bound (32 bands, each carrying one down): about 590,000 a band with a guild (its
counter, its shuffle and inverse, its draw written), so a week of 5 bands costs about 3M. The release profile was not measured.

**Size** (release CASM, `scripts/class-sizes.sh`, scarb 2.20.1): **`Guild` 59,152 CASM felts, 23,803 Sierra felts** (72.2 % of
81,920; 14,576 under the 73,728 line), from 26,321 before the Joust (C3): the Joust, its calendar and its VRF cost 32,831. It stays
under the line, so the Joust stays in `Guild` with a local `Roster`, as the plan's map has it (its estimate was 48,700). No other
class changes.

### Parity

`contracts/fixtures/joust.json`, written by `packages/game-core/scripts/joust-fixture.ts`: the bands of 14 ratings; a win's change
at every difference from -1,000 to 1,000 and the three outcomes at 60 pairs of ratings; 8 guilds' weeks of games as they end, whose
totals, 11ths and players the contract's top ten must give; 10 outcomes; 7 pairings (1 to 52 guilds in up to 5 bands, carries
through empty bands, byes), each guild's opponent from its index; and two whole weeks of seven guilds (12 members down to 1),
played through `Guild`, each registration, the pairing with the fixture's word, each game entered and recorded (one left
unfinished), each settlement and each claim: the opponents, the totals, the 11ths, the players, the outcomes (a draw in the first
week, a total of zero in the second), the ratings to the unit and every member's Cobbles agree. The second week registers with the
ratings the first left, in two bands with a carry.

### Differences from the client, reported

- **The pairing's order inside a band** is the contract's shuffle (`joustDraw`); the mock still pairs with its own draw
  (`joustPairs`, any shuffle): the rules of the pairing are the same, who meets whom inside a band differs. The mock can move to
  `joustDraw` when it plays the chain's weeks.
- **The bands are bounded**: 32 (`joustBandOf` clamps; game-core changed).
- **Registration needs the last joust settled** (1): the mock settles every week when it is read; on chain a guild's (or anyone's)
  `settle` comes first.
- **The day's deck** is `Trial`'s: the context's deck seed is drawn by its first game (#1193), where the mock seeds the day by
  Poseidon.
- **A game left open at the week's end** is never recorded (`Trial` records a game that ends before its context's end): its member
  counts as having played only by a finished game, as the mock counts them.

Open point of #1196, with its default: the Elo's rounding is game-core's, reproduced by the table (1).

Tests: the rules' and the slots' unit tests, the parity, each refusal (`paved::tests::joust`), and a game through the real `Trial`
(`test_a_week_through_trial`: a start and an end each one call to `Guild`). The Joust's modules and tests were built and run alone
(the whole crate's test build does not fit the build machine's memory rule).
