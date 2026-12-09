import { useEffect } from "react";
import { useChatBadge } from "../data/chat-overview";
import { usePlayerGuild } from "../data/guilds";
import { useFollowLists } from "../data/social";
import { usePuzzlePrizes } from "../data/puzzle";
import type { SocialCounts } from "../components/scenes/home-village-scene";

// What waits on the Chat, Guild and Friends pages (#973), for the home's three buttons: its own chunk, fetched after the home,
// so that the social reads stay out of the home's first load. The chat's badge is read with no key (`useChatBadge`, #1221):
// the home never loads the encryption.

/**
 * Reads the guild's badge (#953), the new followers (#954) and the chat's badge (#955, keyless) of `me`, the Inbox's gifts waiting (a Puzzle
 * prize's mail) with it, and tells them; draws nothing.
 */
export default function SocialCount({ me, onCount }: { me: string | null; onCount: (counts: SocialCounts) => void }) {
  const guild = usePlayerGuild(me).data?.badge ?? 0;
  const friends = useFollowLists(me).data?.newFollowers ?? 0;
  const gifts = usePuzzlePrizes(me).data?.filter((p) => !p.claimed).length ?? 0;
  const chat = (useChatBadge(me).data ?? 0) + gifts;
  const guest = me === null;
  useEffect(() => onCount(guest ? { chat: 0, guild: 0, friends: 0 } : { chat, guild, friends }), [guest, chat, guild, friends, onCount]);
  return null;
}
