import { useEffect, useRef } from "react";
import { useSearchParams } from "react-router";
import { CAMPAIGNS } from "@paved/game-core";
import { StoryProgressState } from "../../components/containers/story-panels";
import { StoryScene } from "../../components/scenes/story-scene";
import { RENDERER_ASSETS } from "../../data/renderer-manifest";
import { levelPath, useCampaignUnlocks, useStoryProgress } from "../../data/story";
import { useTileRenders } from "../../data/tile-renders";
import { useAppNavigate } from "../ref";
import { progressState } from "../story-progress-state";

/**
 * `/story` (#546, #592; STORY-PAGE): the campaigns as cards and the levels of the chosen one, with the stars and locks of this
 * device's progress, the body of Play's drawer in the modes' place (`pages/play.tsx`, a chunk of its own), as the stake: the drawer's
 * header says "Story", its Back goes to the modes (`/play`), whatever route the player came from: never into the level just played
 * (#614). The chosen campaign is the address's `?campaign=` (replaced, not pushed), so Back from a level lands on it; a campaign
 * opened since the last visit is chosen instead, so its card is in view while it plays its unlock, once.
 */
export default function StoryCampaigns() {
  const go = useAppNavigate();
  const [params, setParams] = useSearchParams();
  const { progress, source, saved } = useStoryProgress();
  const justUnlocked = useCampaignUnlocks(CAMPAIGNS, progress);
  const renders = useTileRenders(RENDERER_ASSETS);
  const asked = Number(params.get("campaign"));
  // A campaign just opened comes first, over one remembered in the address: its unlock plays once, so its card must be the one in view.
  const campaignId = justUnlocked[0] ?? (CAMPAIGNS.some((c) => c.id === asked) ? asked : undefined);
  // The address follows, once on arrival, so Back from one of its levels lands on it again; a later pick is the player's.
  const followed = useRef(false);
  useEffect(() => {
    if (followed.current) return;
    followed.current = true;
    if (justUnlocked[0] != null && params.get("campaign") !== String(justUnlocked[0])) setParams({ campaign: String(justUnlocked[0]) }, { replace: true });
  }, [justUnlocked, params, setParams]);
  return (
    <StoryScene
      campaigns={CAMPAIGNS}
      progress={progress}
      campaignId={campaignId}
      justUnlocked={justUnlocked}
      renders={renders}
      storageOff={!saved}
      // On chain (#1192): the levels open on the chain's progress only; while it is read, or after a failed read, they say why.
      progressNotice={source.kind === "loading" || source.kind === "error" ? <StoryProgressState state={progressState(source)} /> : undefined}
      onCampaign={(id) => {
        if (params.get("campaign") !== String(id)) setParams({ campaign: String(id) }, { replace: true });
      }}
      onLevel={(c, l) => go(levelPath(c, l))}
    />
  );
}
