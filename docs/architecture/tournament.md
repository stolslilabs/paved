# The Tournament (client)

The weekly individual event, from the design proposal of 2026-11-09: knockout duels on the same cards, in brackets of 64. This note
says what the client runs today. Nothing is on chain: the whole event is the mock ledger's (`VITE_DATA_SOURCE=mock`), and on `chain`
Play shows no Tournament card.

## The calendar

One tournament every week (the owner's ask, as for the Joust, in place of the proposal's weeks 3 and 8 of a season): a new one starts
when one ends.

| When (UTC) | What |
|---|---|
| Monday 00:00 to 24:00 | Registration, in the player's league group. Last week's run is shown, its Cobbles claimed. |
| Tuesday 00:00 | The draw: the small groups are carried down, each group's brackets are drawn. |
| Tuesday to Sunday | One round a day, the round of 64 to the final. One game each, any time that day. |
| The day after a player's last match | Their Cobbles are claimed (a champion's on Monday). |

## The rules (`packages/game-core/src/tournament.ts`)

- A league group is a league's name (nine, Wood to Grand Master). A group with fewer than 16 registered players joins the group below,
  with those it carries (`tournamentGroups`).
- A group fills as few brackets of 64 seats as hold it, balanced (150 players: 3 brackets of 50). The players are dealt in the order
  of the group's shuffle and seated by the reversed bits of their turn (`tournamentDraw`, `tournamentSeatOf`), so the empty seats
  are spread out. No seeding. The shuffle is the contracts' (`tournamentShuffle`, "On chain" below).
- A duel is one game each of the round's 38 cards (every player's cards the same that round, each game in an order of its own), with no
  seasonal bonus. The higher score goes through; at an equal score, the earlier game; not playing loses to any game
  (`tournamentWinner`). A move past the round's end is refused; an unfinished game counts as played with a score of 0, after
  every finished game (`tournamentGameOf`, the contracts' reading, "On chain"); a surrender after the round's end changes nothing (the
  game ended after its round: on chain `Trial` records nothing then), so a settled duel never changes; only the game of the round still to decide resumes
  (Play then starts the next round's).
- A seat left empty by the draw is a bye: the player opposite skips the round. A seat left empty by a match nobody played is not: the
  player opposite goes through only by playing the round's game (`tournamentDuel`).
- Rewards: the Cobbles of the last round reached (5, 10, 20, 40, 80, 150; the champion 300), for a player who played at least one
  game. No XP, no chest.

## Where it lives

- Rules: `packages/game-core/src/tournament.ts`.
- Source and hooks: `packages/app/src/data/tournament-source.ts`, `tournament.ts`. A game's session is the Puzzle's (`useSeededSession`).
- Mock: `packages/app/src/data/mock/tournament.ts` (pure), run by `MockLedger` (`tournament*` methods), given by `mockTournament`. The
  community's players and a field of the mock's own (drawn names, no profile: 34 in Wood down to 2 in Grand Master, so the top groups
  are carried down) register by themselves and their games are drawn; the week is played again from its registrations at each read.
- Pages: `/play/tournament` (a view of Play's drawer; `?view=bracket&week=`, the bracket of that week's run), `/tournament/:gameId`, `/tournament/:gameId/over`.
- Scenes: `scenes/tournament-scene.tsx`, `containers/tournament-end.tsx`, the card in `containers/play-modes.tsx`. The board is the
  Puzzle's (`PuzzlePlay` in `routes/pages/board.tsx`), its meter the opponent's score when they played first.

## Readings of the proposal

Where the proposal leaves a rule open, the client takes the simplest reading:

- "Round of 64, played: 5 Cobbles": a player who never played a game claims nothing, whatever round a bye or an absent opponent took
  them to; one who played claims the Cobbles of the last round they were in, even if they did not play that one.
- "The earlier game" at an equal score is the game whose last move came first.
- A seat next to a bye and a vacant seat (a side of the bracket where nobody played) is vacant, not a bye.
- The league is read when the player registers, from their crowns.
- The opponent's score is shown as soon as they have played ("the one who played first gives the later one a target").
- The duel's sides use the Joust's colours (`--info`, `--joust-rival`): no new token.

## Not done

- The client's chain source: none. The Rust indexer reads the Tournament (#1229, part 2: `services.md`, I7). The contracts are
  built (`Tournament`, #1194, "On chain" below); the mock settles a round when it is read after its day.
- The champion's title in the profile's honours, and the gold frame around the avatar: the result card names the title, nothing else
  shows it.
- Seasons, holidays and the Conquest move nothing: one tournament each week.
- The whole bracket as a drawing: the bracket's view lists the player's path and the last eight.
- The card's own icon: it shows the HUD's trophy; its scene is the proposal's hero image.
- The other brackets of a group, and a ranking of the tournament: a player sees their own bracket.

## On chain (#1194)

`Tournament` (`contracts/src/systems/tournament.cairo`) holds the event: `TournamentComponent` (`components/tournament.cairo`) its
state and entry points, `contracts/src/tournament/` its pure rules (`rules.cairo`) and slots (`packing.cairo`), its calendar
`SchedulableComponent` (kind 2). It is the organiser of `Trial`'s Tournament games (`Organiser` port, context kind 3, period the week,
sub the round): `Trial` plays the games, the Tournament admits and records them.

### The bracket that is never stored

The mock plays every bracket when it is read. On chain nothing may walk the players, so nothing of a bracket is stored: where a
player sits is a function of their index, their group's count and the week's word, and a match is resolved from two stored games
when someone needs its result.

1. **`register()`** (day 0 of an open week, the caller): one call to `Matchmaker` (`Standing` port, its `league` view: the league as
   it would be after a roll into the current season, read when the player registers as the client reads it), the group
   (`league_group`: Wood, then three leagues a group), the group's next index (a counter per week and group). One felt per player and
   week (`Entrant`).
2. **`draw(week)`** (from day 1, anyone, once): the week's VRF word, then the nine counters, the carry (`groups`, the client's
   `tournamentGroups`: a group under 16 with what it carries joins the group below; the groups of a block are numbered from the
   lowest, each in its registration order, `tournamentMergedIndex`), and for each block its shuffle from `Poseidon(word, block)`.
   One felt per group with a player (`GroupDraw`: the block, the group's first index in it, the block's count, the shuffle), and the
   week's first second: the rounds and the claims read it, never the calendar, whose later changes may drop the schedule that
   numbered an old week (two changes after it would make `starts_at` revert, and its runs unclaimable). The draw
   is a transaction of its own: `DrawableComponent` takes only the first VRF consume of a transaction, and a start's is `Trial`'s. The
   client sends it (with `request_random(Tournament, Source::Salt(draw_salt(week)))` first) when `word(week)` is 0.
3. **The seat** (`position`, `place`): the player's index `i` in their block of `n` goes to `k = (a * i + c) mod n`, `a` prime to `n`,
   a bijection; then bracket `k mod B` and turn `k div B` (`B = ceil(n / 64)`), seat the turn's six bits reversed. The client's draw
   dealt a Fisher-Yates shuffle's order the same way; any bijection deals the same positions, so the brackets' sizes and the empty
   seats are exactly the client's (150: 3 of 50; 65: 33 and 32; 17: two start in round 2, fifteen in round 3). Who lands where is the
   shuffle's: game-core now deals in the contract's order (`tournamentShuffle`, `tournamentPosition`, `tournamentDraw(players, seed)`),
   and the mock draws with it.
   - **The shuffle** (`shuffle`): of the seed's low 128 bits, `c` is the high 64 mod `n`, and `a` the first integer prime to `n` from
     `1 + (the low 64 mod (n - 1))`. Among any 40 consecutive integers one is prime to a number with at most nine distinct prime
     factors (Jacobsthal's h(9) = 40), and a `u32` has at most nine: the search is bounded by 64 tries and in practice ends at the
     first or second. An affine map rather than a Feistel walk: it is computed once per block at the draw, and a seat costs one
     multiplication and one remainder, with no cycle-walking whose length depends on the count.
4. **Byes** (`plays`): the other half of a player's match in round `r` holds a player when its node, read as the low bits of a turn,
   is below the bracket's size: one comparison, no table. A seat empty from the draw is a bye; a half whose players all lost or did
   not play is not (the client's vacant seat), as nothing of it is stored and the player opposite goes through only by playing.
5. **`enter`** (`Organiser`, from `Trial`'s start of a round's game, on the round's day): the player's seat as in 3; a match this round
   (`plays`), not entered this round, and their previous match (the last round before with a match, `previous_match`) entered and won:
   resolved from its two games, the player's and the other half's (`beats`, the client's `tournamentWinner`: the higher score, then
   the earlier game, at a full tie the lower side; not playing loses). Only the half's winner may have entered the round, so the other
   half's game is its winner's. Writes the round's game on the player's side (a felt per week, block, bracket, round and side: `Duel`)
   and the player's last round. The proposal wrote the match's winner too; nothing reads it, as a match is resolved from its two games
   wherever it is needed, so it is not written.
6. **`record`** (`Organiser`, from `Trial`'s end of the game before the round's end): the score and time on the player's side. It never
   reverts for `Trial` (C1's rule): a result that matches no entered game is ignored.
7. **`claim(week)`**: the player's last match (`Entrant.last`) resolved: lost, the run ends there; won, it ends at the next match
   (`next_match`, not played: it loses) or, with none, with the bracket (the champion). Once that round is over (the champion's: the
   final's end, the next Monday), the Cobbles of the round reached (5 to 150, the champion 300) by one call (`Purse`, `Account`, which
   must allow `Tournament` as a reporter). A player who never entered a game claims nothing (`'Tournament: no game played'`).

### Constant cost

Every entry point reads and writes a fixed number of slots, whatever the number of players; its loops are bounded by the nine groups,
the six rounds, the six bits of a seat or the 64 tries of the shuffle.

| Entry point | Reads | Writes | Calls | L2 gas, test (release) |
|---|---|---|---|---:|
| `register` | the calendar, the player's slot, the group's counter | 2 | 1 (`Matchmaker.league`) | 1,065,920 (610,080) |
| `draw` | the calendar, the word, 9 counters | the word, the week's start, 1 per group with a player (at most 9) | the VRF | 4,894,892 (2,303,901) with 9 blocks |
| `enter`, a first match | the week's start, the player's slot, the group's draw | 2 | none | 1,442,973 (599,163) |
| `enter`, a later match | + the two games of the previous match | 2 | none | 1,945,659 (758,129) |
| `record` | the player's slot, the side's game | 1 | none | 674,720 (368,770) |
| `claim` | the player's slot, the group's draw, the two games, the week's start | 1 | 1 (`Account.credit`) | 1,277,223 (720,593) |

Measured by `contracts/tests/gas.cairo` v1 to v6, each remote call to a stand-in (`StandingMock`, `PurseMock`, `FixedVrfProvider`):
the figure is the Tournament's own and one call. `Matchmaker.league`, `Account.credit` and a VRF draw have their own gas tests. Calls
(the plan's budget): register 1, a game's start 1 and its end 1 (`Trial` to the Tournament), a claim 1.

**Size** (release CASM, `scripts/class-sizes.sh`): `Tournament` 26,630 felts (32.5 % of the cap, the line 73,728). The plan's map
estimated 15,000; about 10,000 of it is the calendar (`SchedulableComponent`, its ABI and the admin's change), the drawable, the
owner and the upgrade. No other class changes.

### Parity

`contracts/fixtures/tournament.json`, written by `packages/game-core/scripts/tournament-fixture.ts`: the carry of seven count vectors,
the shuffles of nine groups (1 to 223,092,870 players), and three whole weeks (85 players in two blocks, one of two brackets of 41
with a carry; 18 carried through three empty groups; 2 who meet in the final only). game-core plays each week on materialised
brackets with its own rules (`tournamentNextRound`); `paved::tests::tournament` plays the same weeks through the contract (each game
the fixture played entered and recorded as `Trial` would, which fails if the contract refuses one) and claims: every seat and every
player's Cobbles agree. Scores and seconds repeat on purpose, so ties of score and of time are decided.

### Differences from the client, reported

- **An unfinished game** (settled by the Overseer's interim default, the owner deciding later). The client counted a game unfinished
  at the round's end with its score at its last move. On chain `Trial` records a game only when it ends before its context's end
  (#1193), so the Tournament sees an entered game with no result: it counts as played, with a score of 0 at the latest time (it beats
  a player who did not play, loses to any finished game, and at a tie of two unfinished games the lower side goes through). One
  reading for both: game-core's `tournamentGameOf` and the mock now count it so; the fixture's weeks hold unfinished games.
- **The draw's order** is the contract's shuffle (above): game-core and the mock changed, the rules of the draw did not.
- **The order of a block's players**: the lowest group's first, each group in its registration order (the mock listed a block's
  players in their registration order across groups). game-core's `tournamentMergedIndex`; the mock follows it.
- **The calendar**: registration is the period's day 0 and round `r` its day `r` (`day_in_period`), as the client's
  `tournamentRoundOf`; the schedule's phase offset must stay 1 day (the default) for the client's `tournamentPhaseOf` to agree.
- **The draw** is a transaction of its own (above); the client sends it before the first start of round 1 when nobody has.

Open points of #1194, with their defaults: the league is read by a call at registration (1); a group under 16 with nobody below
follows the client's rule, `tournamentGroups`, the lowest keeping whoever it has (2).

Tests: the rules' and the slots' unit tests, the parity, each refusal, and a week through the real `Trial` and `Matchmaker`
(`test_a_week_through_trial_and_matchmaker`: the league read, a start and an end each one call, the claim on `Account`). The
Tournament's modules and tests were also built and run alone (the whole crate's test build does not fit the build machine's memory
rule): 41 tests passed, the gas figures above are that run's; the week through `Trial` and `Matchmaker` runs in CI.
