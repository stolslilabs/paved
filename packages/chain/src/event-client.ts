import type { Codecs } from "./abis";
import { ColossusViews, ColossusWrites } from "./colossus";
import type { Deployment } from "./deployment";
import { GuildViews, GuildWrites } from "./guild";
import { MasterpieceViews, MasterpieceWrites } from "./masterpiece";
import { TournamentViews, TournamentWrites } from "./tournament";
import { TrialViews, TrialWrites } from "./trial";
import type { CallProvider } from "./views";
import { VoyageViews, VoyageWrites } from "./voyage";
import type { PavedWriter } from "./writer";

// The Puzzle's and the weekly events' contracts of one deployment (#1329): their views, and the writes of one account. Each part
// refuses its reads (`not-configured`) and its writes (`WriteError`, nothing sent) where the deployment has no address for it.

export interface EventViews {
  trial: TrialViews;
  tournament: TournamentViews;
  guild: GuildViews;
  voyage: VoyageViews;
  masterpiece: MasterpieceViews;
  colossus: ColossusViews;
}

export interface EventWrites {
  trial: TrialWrites;
  tournament: TournamentWrites;
  guild: GuildWrites;
  voyage: VoyageWrites;
  masterpiece: MasterpieceWrites;
  colossus: ColossusWrites;
}

export function eventViews(provider: CallProvider, deployment: Deployment, codecs: Codecs): EventViews {
  return {
    trial: new TrialViews(provider, deployment, codecs),
    tournament: new TournamentViews(provider, deployment, codecs),
    guild: new GuildViews(provider, deployment, codecs),
    voyage: new VoyageViews(provider, deployment, codecs),
    masterpiece: new MasterpieceViews(provider, deployment, codecs),
    colossus: new ColossusViews(provider, deployment, codecs),
  };
}

/** The writes of the account behind `writer` (`PavedClient.writer`): one write at a time across all of them and the game's. */
export function eventWrites(provider: CallProvider, deployment: Deployment, codecs: Codecs, writer: Pick<PavedWriter, "address" | "sendCalls">): EventWrites {
  return {
    trial: new TrialWrites(provider, deployment, codecs, writer),
    tournament: new TournamentWrites(provider, deployment, codecs, writer),
    guild: new GuildWrites(provider, deployment, codecs, writer),
    voyage: new VoyageWrites(provider, deployment, codecs, writer),
    masterpiece: new MasterpieceWrites(provider, deployment, codecs, writer),
    colossus: new ColossusWrites(provider, deployment, codecs, writer),
  };
}
