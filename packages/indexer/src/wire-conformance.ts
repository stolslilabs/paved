// Compile-time check (#1219): the protocol crate's generated indexer answers (packages/chain/src/wire.ts) are the answers
// this indexer serves (api.ts), type for type, identical. A field added, removed, retyped or made optional on one side alone
// fails the typecheck. Leaves with api.ts when the Rust indexer replaces this one (I5, #1227). No runtime code.

import type * as Api from "./api.ts";
import type * as Wire from "../../chain/src/wire.ts";

type Is<T extends true> = T;
// TypeScript's identity relation, not assignability: an optional field added or removed on one side alone fails too, at
// any depth (an object type's members are compared by name, optionality and type).
type Same<A, B> = (<T>() => T extends A ? 1 : 2) extends <T>() => T extends B ? 1 : 2 ? true : false;

export type WireConformance = [
  Is<Same<Wire.ApiHead, Api.ApiHead>>,
  Is<Same<Wire.IndexerState, Api.IndexerState>>,
  Is<Same<Wire.GameContract, Api.GameContract>>,
  Is<Same<Wire.Envelope, Api.Envelope>>,
  Is<Same<Wire.ErrorAnswer, Api.ErrorAnswer>>,
  Is<Same<Wire.UnavailableAnswer, Api.UnavailableAnswer>>,
  Is<Same<Wire.HeadAnswer, Api.HeadAnswer>>,
  Is<Same<Wire.TournamentsAnswer, Api.TournamentsAnswer>>,
  Is<Same<Wire.TournamentAnswer, Api.TournamentAnswer>>,
  Is<Same<Wire.LeaderboardAnswer, Api.LeaderboardAnswer>>,
  Is<Same<Wire.PlayerAnswer, Api.PlayerAnswer>>,
  Is<Same<Wire.PlayerGamesAnswer, Api.PlayerGamesAnswer>>,
  Is<Same<Wire.GameAnswer, Api.GameAnswer>>,
  Is<Same<Wire.EntryAnswer, Api.EntryAnswer>>,
  Is<Same<Wire.DefinitionsAnswer, Api.DefinitionsAnswer>>,
  Is<Same<Wire.PlayerQuestsAnswer, Api.PlayerQuestsAnswer>>,
  Is<Same<Wire.PlayerAchievementsAnswer, Api.PlayerAchievementsAnswer>>,
  Is<Same<Wire.PlayerCobblesAnswer, Api.PlayerCobblesAnswer>>,
  Is<Same<Wire.PacksAnswer, Api.PacksAnswer>>,
  Is<Same<Wire.PlayerPacksAnswer, Api.PlayerPacksAnswer>>,
  Is<Same<Wire.SkinsAnswer, Api.SkinsAnswer>>,
  Is<Same<Wire.PlayerSkinsAnswer, Api.PlayerSkinsAnswer>>,
  Is<Same<Wire.PlayerReferralsAnswer, Api.PlayerReferralsAnswer>>,
  Is<Same<Wire.PlayerAttacksAnswer, Api.PlayerAttacksAnswer>>,
  Is<Same<Wire.PlayerAttackAnswer, Api.PlayerAttackAnswer>>,
  Is<Same<Wire.PlayerClaimsAnswer, Api.PlayerClaimsAnswer>>,
  Is<Same<Wire.PlayerVaultClaimsAnswer, Api.PlayerVaultClaimsAnswer>>,
  Is<Same<Wire.NameHolderAnswer, Api.NameHolderAnswer>>,
];
