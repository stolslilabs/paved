// Compile-time checks of the generated wire types (#1219): every refusal game-core's rules give is one of the social
// service's stable codes, so a client maps the service's refusals to the texts it shows today. No runtime code.

import type { BlockRefusal, ChatRefusal, FollowRefusal, GuildRefusal } from "@paved/game-core";
import type { ErrorCode } from "./wire";

type Is<T extends true> = T;
type Within<A, B> = [A] extends [B] ? true : false;

export type WireRefusalChecks = [
  Is<Within<ChatRefusal, ErrorCode>>,
  Is<Within<FollowRefusal, ErrorCode>>,
  Is<Within<BlockRefusal, ErrorCode>>,
  Is<Within<GuildRefusal, ErrorCode>>,
  Is<Within<"unknown-player", ErrorCode>>,
];
