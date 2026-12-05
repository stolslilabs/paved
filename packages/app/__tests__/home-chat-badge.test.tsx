import { render, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { guildConversation, type GuildDraft } from "@paved/game-core";
import { describe, expect, it, vi } from "vitest";
import type { SocialCounts } from "../src/components/scenes/home-village-scene";
import { DataProvider } from "../src/data";
import { MockLedger } from "../src/data/mock/ledger";
import { mockSocial } from "../src/data/mock/overlay";
import type { ChatSource, GuildSource, SocialSource } from "../src/data/social-source";
import SocialCount from "../src/routes/social-count";
import { fakeSources, memoryStore } from "./data-fakes";

// The home's chat badge with no key (#1221's acceptance: no page that does not use the chat loads its encryption). The home
// reads the chat through `SocialCount` alone; on a device whose chat holds sealed messages, it shows their count and never
// loads the encryption. Writing those messages does (the Chat page's part), so the loads are counted from the home's mount.

const loads = vi.hoisted(() => ({ count: 0 }));
vi.mock("../src/data/encryption", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../src/data/encryption")>();
  return {
    ...actual,
    loadEncryption: () => {
      loads.count++;
      return actual.loadEncryption();
    },
  };
});

/** 2026-10-31 12:00 UTC. */
const T0 = 1_793_448_000;
const ME = "0xabc001";
const OTHER = "0xabc002";
const draft: GuildDraft = { name: "Stone Road", emblem: { icon: 1, primary: 2, secondary: 3 }, description: "We pave.", joinType: "open", requirements: { level: 0, crowns: 0 } };

type Social = SocialSource & GuildSource & { chat: ChatSource };

describe("the home's chat badge (#1221)", () => {
  it("counts the sealed messages not read yet, and never loads the encryption", async () => {
    const store = memoryStore();
    const clock = { now: T0 };
    const ledger = () => new MockLedger({ store: () => store, seller: "0x3", latencyMs: 0, now: () => clock.now });
    // Another player of the device writes twice in the guild's conversation: two sealed messages ME has not read.
    const writer = mockSocial(ledger()) as Social;
    const gid = await writer.createGuild(ME, draft);
    await writer.joinGuild(OTHER, gid);
    clock.now += 1;
    await writer.chat.send(OTHER, guildConversation(gid), "one");
    clock.now += 2;
    await writer.chat.send(OTHER, guildConversation(gid), "two");
    expect(loads.count).toBeGreaterThan(0);

    // The home, opened again on that device.
    loads.count = 0;
    const social = mockSocial(ledger()) as Social;
    const { sources } = fakeSources({ social });
    const counts: SocialCounts[] = [];
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    const view = render(
      <QueryClientProvider client={client}>
        <DataProvider sources={sources}>
          <SocialCount me={ME} onCount={(c) => void counts.push(c)} />
        </DataProvider>
      </QueryClientProvider>,
    );
    await waitFor(() => expect(counts.at(-1)?.chat).toBe(2));
    // What the Chat page reads agrees, and only it loads the encryption.
    expect(loads.count).toBe(0);
    expect((await social.chat.overview(ME)).badge).toBe(2);
    expect(loads.count).toBe(1);
    view.unmount();
  });

  it("is told when a write on the device changes it", async () => {
    const store = memoryStore();
    const clock = { now: T0 };
    const social = mockSocial(new MockLedger({ store: () => store, seller: "0x3", latencyMs: 0, now: () => clock.now })) as Social;
    const gid = await social.createGuild(ME, draft);
    await social.joinGuild(OTHER, gid);
    clock.now += 1;
    const told = vi.fn();
    const stop = social.chat.subscribeBadge(ME, told);
    expect(await social.chat.badge(ME)).toBe(0);
    await social.chat.send(OTHER, guildConversation(gid), "hello");
    expect(told).toHaveBeenCalled();
    expect(await social.chat.badge(ME)).toBe(1);
    stop();
  });
});
