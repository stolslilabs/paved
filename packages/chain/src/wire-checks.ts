// Compile-time checks of the generated wire types (#1219) against game-core's social rules: every refusal the rules give is
// one of the social service's stable codes, so a client maps the service's refusals to the texts it shows today, and the
// kinds both sides name (a conversation's, a private standing, a report's reason) are the same strings. No runtime code.

import type { BlockRefusal, ChatKind, ChatRefusal, ChatReportReason, FollowRefusal, GuildRefusal, PrivateStanding } from "@paved/game-core";
import type * as Wire from "./wire";

type Is<T extends true> = T;
type Within<A, B> = [A] extends [B] ? true : false;
type Same<A, B> = (<T>() => T extends A ? 1 : 2) extends <T>() => T extends B ? 1 : 2 ? true : false;

export type WireRefusalChecks = [
  Is<Within<ChatRefusal, Wire.ErrorCode>>,
  Is<Within<FollowRefusal, Wire.ErrorCode>>,
  Is<Within<BlockRefusal, Wire.ErrorCode>>,
  Is<Within<GuildRefusal, Wire.ErrorCode>>,
  Is<Within<"unknown-player", Wire.ErrorCode>>,
  Is<Same<ChatKind, Wire.ChatKind>>,
  Is<Same<PrivateStanding, Wire.PrivateStanding>>,
  Is<Same<ChatReportReason, Wire.ReportReason>>,
];
