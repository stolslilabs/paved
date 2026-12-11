import { COLOSSUS_CELL, IndexerError, ViewError, colossusBoardCount, colossusCell, tilePlacedOf, type ColossusSite, type ColossusViews, type wire } from "@paved/chain";
import {
  COLOSSUS_DAYS,
  COLOSSUS_DAY_S,
  COLOSSUS_DISTRICT,
  COLOSSUS_DISTRICT_HOLES,
  COLOSSUS_HEART,
  COLOSSUS_HEART_SHARE,
  COLOSSUS_MONUMENTS,
  COLOSSUS_NAME_TILES,
  COLOSSUS_TIERS,
  COLOSSUS_TOP,
  ColossusBoard,
  colossusChainSource,
  colossusEndsAt,
  colossusLots,
  colossusRingsFor,
  colossusSeasonOf,
  colossusSize,
  colossusTopCobbles,
  colossusWeekStart,
  type ColossusCard,
  type ColossusSeason,
} from "@paved/game-core";
import type {
  ColossusBoardState,
  ColossusBuilderRow,
  ColossusHardHoleState,
  ColossusLotState,
  ColossusOptions,
  ColossusResult,
  ColossusSource,
  ColossusState,
  ColossusTierState,
} from "../colossus-source";
import { chainProfile, once, sent, type PlayChain } from "./play";

// The Colossus on chain (#1329): `Colossus`'s site, boards, hands and builders from its views, the week's gauge, tiers, lots, builders
// and history from the Rust indexer (`/v1/colossus/weeks/*`). What the chain does not hold is derived as the mock derives it, with
// game-core: the monument and its lots' names (client constants), a board's start (`colossusChainSource`, from the week's seed: the
// pre-built tiles), and the analysis of a board (its hard holes, where a tile may go), on the board replayed from its start and the
// indexer's tiles in order (`ColossusBoard`), checked against the contract's cells.
//
// The chain asks for the week's site to be opened (a VRF draw of its seed) and every board raised before a first tile; anyone may do
// both. The mock has no such step: a tile laid here opens the site and raises its boards first, in as few transactions as it can.

const SEASONS: readonly ColossusSeason[] = ["winter", "spring", "summer", "autumn"];
/** The hard holes the state lists, as the mock's: the hardest first. */
const HARD_HOLES = 5;
/** The most boards whose hard holes the state reads (one indexer read and one replay each): a larger site lists none. */
const HARD_HOLE_BOARDS = 64;
/** The indexer's largest page. */
const PAGE = 100;
/** The boards raised in one transaction. */
const RAISE_BATCH = 50;
/** What the screens call a builder with no name. */
const NO_NAME = "A builder";

const seasonOf = (season: number): ColossusSeason => SEASONS[season] ?? "winter";
const same = (a: string, b: string | null): boolean => b !== null && BigInt(a) === BigInt(b);
const sideOf = (board: number): number => (board === 0 ? COLOSSUS_HEART : COLOSSUS_DISTRICT);
/** A board's holes at its start: 36 of 64 cells (144 of 256 for the heart). */
const startHolesOf = (board: number): number => (sideOf(board) ** 2 * COLOSSUS_DISTRICT_HOLES) / COLOSSUS_DISTRICT ** 2;
/** The stones a share of the site in percent asks (`Colossus.stonesFor`). */
const stonesFor = (cells: number, share: number): number => Math.ceil((cells * share) / 100);

/** A read of the indexer that is null where it answers 404 (a site not opened, a board not raised). */
async function found<T>(read: Promise<T>): Promise<T | null> {
  try {
    return await read;
  } catch (error) {
    if (error instanceof IndexerError && error.kind === "not-found") return null;
    throw error;
  }
}

/** A board at its start, as the contract raises it from the week's seed: its pre-built tiles, their closed structures stones of nobody. */
export function startOf(week: number, seed: string, board: number): ColossusBoard {
  const size = sideOf(board);
  return new ColossusBoard(board, size, colossusChainSource(week, BigInt(seed)).board(board, size, startHolesOf(board)));
}

/**
 * A raised board replayed: its start, then the indexer's tiles in order, each by game-core's rules (which seal the holes no card can
 * take any more). Checked against the contract's cells: the indexer may not have the last tiles yet, and a board read short throws.
 */
export function replayOf(week: number, seed: string, board: number, tiles: readonly wire.ColossusTile[], cells: readonly number[]): ColossusBoard {
  const replica = startOf(week, seed, board);
  for (const t of tiles) replica.place(t.plan, { orientation: t.orientation, x: t.x, y: t.y }, t.player_id);
  cells.forEach((code, i) => {
    const x = i % replica.size;
    const y = Math.floor(i / replica.size);
    const tile = colossusCell(code);
    const laid = replica.tileAt(x, y);
    const agrees = code === COLOSSUS_CELL.sealed ? replica.isSealed(x, y) : tile === null ? replica.isHole(x, y) : laid !== null && laid.plan === tile.plan && laid.orientation === tile.orientation;
    if (!agrees) throw new Error("Colossus: the indexer has not caught up with this board yet, try again in a moment");
  });
  return replica;
}

function tiersOf(answer: wire.ColossusWeekAnswer | null, cells: number, claimed: number): ColossusTierState[] {
  return COLOSSUS_TIERS.map((tier, i) => {
    const indexed = answer?.tiers.find((t) => t.tier === i);
    return {
      share: indexed?.share ?? tier.share,
      stones: indexed?.stones ?? stonesFor(cells, tier.share),
      cobbles: indexed?.cobbles ?? tier.cobbles,
      reachedAt: indexed?.reached_at ?? null,
      claimed: ((claimed >> i) & 1) === 1,
    };
  });
}

const rowOf = (b: wire.ColossusBuilder, viewer: string | null): ColossusBuilderRow => ({
  place: b.place,
  profile: chainProfile(b.player_id, b.name),
  tiles: b.tiles,
  stones: b.stones,
  cobbles: b.cobbles,
  me: same(b.player_id, viewer),
});

/** The name of the builder who completed the site: the top ten's, else none read here. */
const capstoneOf = (answer: wire.ColossusWeekAnswer): string | null =>
  answer.completed === null ? null : (answer.top.find((b) => same(b.player_id, answer.completed!.capstone))?.name ?? NO_NAME);

/** A finished week as the viewer lived it; a week whose site never opened reads empty. */
function resultOf(week: number, answer: wire.ColossusWeekAnswer | null, viewer: string | null): ColossusResult {
  const season = answer ? seasonOf(answer.season) : colossusSeasonOf(week);
  const monument = COLOSSUS_MONUMENTS[season];
  const own = answer?.own ?? null;
  const tiers = tiersOf(answer, answer?.cells ?? 0, own?.claimed ?? 0);
  const reached = tiers.reduce((sum, t) => sum + (t.reachedAt !== null ? t.cobbles : 0), 0);
  return {
    week,
    season,
    monument: monument.name,
    stone: monument.stone,
    stones: answer?.stones ?? 0,
    cells: answer?.cells ?? 0,
    builders: answer?.builders ?? 0,
    completedAt: answer?.completed?.at ?? null,
    capstone: answer ? capstoneOf(answer) : null,
    plaque: (answer?.top ?? []).slice(0, COLOSSUS_TOP).map((b) => rowOf(b, viewer)),
    tiers,
    me:
      own && own.place !== null
        ? {
            place: own.place,
            tiles: own.tiles,
            stones: own.stones,
            named: own.tiles >= COLOSSUS_NAME_TILES,
            // The contract ranks a builder from their first tile, with no stone too, and pays the top ten's place whatever its
            // stones (`Colossus::claim`): a top-ten builder with no stone still gets it (0 past the tenth).
            cobbles: reached + colossusTopCobbles(own.place),
            toClaim: own.to_claim + own.top_cobbles,
          }
        : null,
  };
}

/** The viewer's hand on `day`: that day's three and the day before's (inside the week), less the cards used (bit `3 d + s`). */
async function handOf(views: ColossusViews, viewer: string, week: number, day: number): Promise<ColossusCard[]> {
  const days = [day - 1, day].filter((d) => d >= 0 && d < COLOSSUS_DAYS);
  const [plans, builder] = await Promise.all([Promise.all(days.map((d) => views.hand(viewer, week, d))), views.builder(viewer, week)]);
  return days
    .flatMap((d, i) => plans[i]!.map((plan, slot) => ({ card: d * 3 + slot, day: d, plan })))
    .filter((c) => ((builder.used >> c.card) & 1) === 0);
}

/** A board raised already, by another builder first: the state wanted (`Colossus`'s refusal `raised`). */
const RAISED = { reason: "raised", revert: "Colossus: raised" };

export function chainColossus(chain: PlayChain): ColossusSource {
  const views = chain.views.colossus;

  /** The current week, today (0 Monday to 6 Sunday) and whether the calendar takes tiles, on the contract's clock. */
  const today = async (): Promise<{ week: number; day: number; open: boolean }> => {
    const clock = await views.clock(await chain.now());
    return { week: clock.period, day: Math.min(clock.day, COLOSSUS_DAYS - 1), open: clock.open };
  };

  /**
   * The week's site, opened first when it is not (#1329: the mock's site is always there). Opening asks the VRF for the site's
   * seed, which every board's start and every hand follow: before it nothing can be shown or played. Anyone may open it, once, while
   * the week runs; the viewer's own visit opens it when they are the signer. Another builder's open first is the state wanted.
   */
  const siteOf = async (week: number, open: boolean, viewer: string | null): Promise<ColossusSite> => {
    const site = await views.site(week);
    if (site.opened || !open || viewer === null) return site;
    let writes;
    try {
      writes = chain.writes().colossus;
    } catch {
      return site;
    }
    if (!same(writes.player, viewer)) return site;
    await once(() => writes.open(week), { reason: "opened", revert: "Colossus: opened" });
    return views.site(week);
  };

  /** Whether `board` of a site takes tiles: the week runs, the site is not complete, and the heart asks a gauge of 50%. */
  const openOf = (site: ColossusSite, open: boolean, board: number): boolean => {
    const cells = colossusSize(site.rings).cells;
    return open && site.opened && site.stones < cells && (board !== 0 || site.stones >= stonesFor(cells, COLOSSUS_HEART_SHARE));
  };

  /** A board of the site as game-core analyses it: its start where it is not raised yet, else its start and the tiles laid. */
  const analysed = async (week: number, seed: string, board: number): Promise<ColossusBoard> => {
    const counters = await views.board(week, board);
    if (!counters.raised) return startOf(week, seed, board);
    const [answer, cells] = await Promise.all([found(chain.indexer().colossusBoard(week, board)), views.cells(week, board)]);
    if (answer?.compacted) throw new Error("Colossus: this week's board is no longer kept in full");
    return replayOf(week, seed, board, answer?.tiles ?? [], cells);
  };

  /** The day's hard holes of the site's open boards, the hardest first; the viewer's hand says which they hold a card for. */
  const hardHolesOf = async (week: number, seed: string, answer: wire.ColossusWeekAnswer, hand: readonly ColossusCard[]): Promise<ColossusHardHoleState[]> => {
    const boards = colossusBoardCount(answer.rings);
    if (boards > HARD_HOLE_BOARDS) return [];
    const lots = colossusLots(answer.rings);
    const raised = answer.boards.filter((b) => b.board !== 0 || answer.heart_open).map((b) => b.board);
    const found = await Promise.all(
      raised.map(async (board) => {
        try {
          return { board, holes: (await analysed(week, seed, board)).hardHoles() };
        } catch {
          // A board the indexer has not caught up with is left out until the next read.
          return { board, holes: [] };
        }
      }),
    );
    return found
      .flatMap(({ board, holes }) =>
        holes.map((h) => {
          const mine = hand.some((c) => h.plans.includes(c.plan));
          return {
            board,
            lot: board === 0 ? "Heart" : (lots.find((l) => l.board === board)?.name ?? `${board}`),
            x: h.x,
            y: h.y,
            cards: h.cards,
            // The chain does not say who holds which card (each builder's used cards are theirs): only the viewer is counted.
            holders: mine ? 1 : 0,
            mine,
          };
        }),
      )
      .sort((a, b) => a.cards - b.cards || a.holders - b.holders || a.board - b.board)
      .slice(0, HARD_HOLES);
  };

  return {
    async state(viewer) {
      const { week, day, open } = await today();
      const indexer = chain.indexer();
      const site = await siteOf(week, open, viewer);
      const [answer, last, hand, builder] = await Promise.all([
        found(indexer.colossusWeek(week, viewer)),
        week > 0 ? found(indexer.colossusWeek(week - 1, viewer)) : Promise.resolve(null),
        viewer === null ? Promise.resolve([]) : handOf(views, viewer, week, day),
        viewer === null ? Promise.resolve(null) : views.builder(viewer, week),
      ]);
      // Before the site opens its rings are not drawn: they will be those the last site's builders ask (`rules::rings_for`).
      const rings = answer?.rings ?? (site.opened ? site.rings : colossusRingsFor(last?.builders ?? 0));
      const size = colossusSize(rings);
      const season = answer ? seasonOf(answer.season) : colossusSeasonOf(week);
      const monument = COLOSSUS_MONUMENTS[season];
      const own = answer?.own ?? null;
      const top = (answer?.top ?? []).map((b) => rowOf(b, viewer));
      const lots: ColossusLotState[] = colossusLots(rings).map((l) => {
        const raised = answer?.boards.find((b) => b.board === l.board);
        // A board not raised yet: its start's holes, and no stone set on chain.
        return { ...l, cells: sideOf(l.board) ** 2, stones: raised?.stones ?? 0, holes: raised?.holes ?? startHolesOf(l.board) };
      });
      const tenth = top[COLOSSUS_TOP - 1];
      const tiles = builder?.tiles ?? 0;
      const place = tiles > 0 ? (own?.place ?? null) : null;
      const stones = builder?.stones ?? 0;
      return {
        week,
        day,
        endsAt: colossusEndsAt(week),
        nextDayAt: colossusWeekStart(week) + (day + 1) * COLOSSUS_DAY_S,
        season,
        monument: monument.name,
        stone: monument.stone,
        side: size.lots,
        cells: answer?.cells ?? size.cells,
        stones: answer?.stones ?? 0,
        builders: answer?.builders ?? 0,
        heartOpen: answer?.heart_open ?? false,
        completedAt: answer?.completed?.at ?? null,
        capstone: answer ? capstoneOf(answer) : null,
        tiers: tiersOf(answer, answer?.cells ?? size.cells, own?.claimed ?? 0),
        lots,
        hardHoles: answer && site.opened && open ? await hardHolesOf(week, await views.seed(week), answer, hand) : [],
        top: [...top.slice(0, COLOSSUS_TOP), ...(own && own.place !== null && own.place > COLOSSUS_TOP ? [{ place: own.place, profile: chainProfile(viewer!), tiles: own.tiles, stones: own.stones, cobbles: 0, me: true }] : [])],
        me:
          viewer === null
            ? null
            : {
                hand,
                tiles,
                stones,
                place,
                behind: place === null ? null : place <= COLOSSUS_TOP || !tenth ? 0 : Math.max(0, tenth.stones - stones),
                named: tiles >= COLOSSUS_NAME_TILES,
                toClaim: own?.to_claim ?? 0,
              },
        result: resultOf(week - 1, last, viewer),
      };
    },

    async builders(viewer) {
      const { week } = await today();
      const rows: ColossusBuilderRow[] = [];
      for (let offset = 0; ; offset += PAGE) {
        const page = await found(chain.indexer().colossusBuilders(week, { limit: PAGE, offset, viewer }));
        if (!page) return rows;
        rows.push(...page.entries.map((b) => rowOf(b, viewer)));
        if (page.entries.length < PAGE || rows.length >= page.builders) return rows;
      }
    },

    async board(viewer, board) {
      const { week, day, open } = await today();
      const site = await siteOf(week, open, viewer);
      if (!site.opened || !Number.isSafeInteger(board) || board < 0 || board >= colossusBoardCount(site.rings)) {
        throw new ViewError("not-available", `Colossus: the site has no board ${board}`);
      }
      const seed = await views.seed(week);
      const start = startOf(week, seed, board);
      const [counters, hand] = await Promise.all([views.board(week, board), viewer === null ? Promise.resolve([]) : handOf(views, viewer, week, day)]);
      const name = board === 0 ? "Heart" : (colossusLots(site.rings).find((l) => l.board === board)?.name ?? `${board}`);
      const shown: ColossusBoardState = {
        week,
        board,
        name,
        heart: board === 0,
        size: start.size,
        open: openOf(site, open, board),
        tiles: [],
        sealed: [],
        holes: start.holes,
        stones: start.stones,
        hand,
      };
      // A board not raised yet shows the start its raise will set (a tile laid raises it first).
      if (!counters.raised) return { ...shown, tiles: start.tiles().map((t) => ({ x: t.x, y: t.y, plan: t.plan, orientation: t.orientation, stone: t.stone, prebuilt: true, mine: false })) };
      const [cells, answer] = await Promise.all([views.cells(week, board), found(chain.indexer().colossusBoard(week, board))]);
      // Whose each tile is: the indexer's tiles (a tile it has not yet is shown as nobody's until the next read).
      const by = new Map((answer?.tiles ?? []).map((t) => [`${t.x},${t.y}`, t.player_id]));
      const tiles: ColossusBoardState["tiles"] = [];
      const sealed: ColossusBoardState["sealed"] = [];
      cells.forEach((code, i) => {
        const x = i % start.size;
        const y = Math.floor(i / start.size);
        if (code === COLOSSUS_CELL.sealed) sealed.push({ x, y });
        const tile = colossusCell(code);
        if (!tile) return;
        const owner = by.get(`${x},${y}`);
        tiles.push({ x, y, plan: tile.plan, orientation: tile.orientation, stone: tile.stone, prebuilt: start.tileAt(x, y) !== null, mine: owner !== undefined && same(owner, viewer) });
      });
      return { ...shown, tiles, sealed, holes: counters.holes, stones: counters.stones };
    },

    async options(viewer, board, card) {
      const { week, day, open } = await today();
      const site = await siteOf(week, open, viewer);
      if (!site.opened || board < 0 || board >= colossusBoardCount(site.rings) || !openOf(site, open, board)) return { placements: [], refused: [] };
      const held = (await handOf(views, viewer, week, day)).find((c) => c.card === card);
      if (!held) return { placements: [], refused: [] };
      const target = await analysed(week, await views.seed(week), board);
      const placements: ColossusOptions["placements"] = [];
      const refused = new Map<string, { x: number; y: number }>();
      for (const { sides: _sides, ...p } of target.candidates(held.plan)) {
        if (target.refusal(held.plan, p) === null) placements.push({ ...p, stones: target.preview(held.plan, p) });
        else refused.set(`${p.x},${p.y}`, { x: p.x, y: p.y });
      }
      for (const p of placements) refused.delete(`${p.x},${p.y}`);
      return { placements, refused: [...refused.values()] };
    },

    async place(player, tile) {
      const { week } = await today();
      const writes = chain.writes().colossus;
      // The site opened and every board raised first: the chain asks both before a first tile.
      let site = await views.site(week);
      if (!site.opened) {
        await once(() => writes.open(week), { reason: "opened", revert: "Colossus: opened" });
        site = await views.site(week);
      }
      const boards = colossusBoardCount(site.rings);
      // Anyone may raise a board, once (`Colossus: raised` after): a batch another builder raised a board of first reverts whole, so
      // the boards still down are read again and raised, until none is (each pass raises at least one, or finds it raised).
      for (let pass = 0; site.raised < boards && pass <= boards; pass += 1) {
        const counters = await Promise.all(Array.from({ length: boards }, (_, b) => views.board(week, b)));
        const unraised = counters.flatMap((c, b) => (c.raised ? [] : [b]));
        for (let at = 0; at < unraised.length; at += RAISE_BATCH) {
          const raised = await sent(() => writes.raiseAll(week, unraised.slice(at, at + RAISE_BATCH)), RAISED);
          if (!raised) break;
        }
        site = await views.site(week);
      }
      const cells = colossusSize(site.rings).cells;
      const heart = stonesFor(cells, COLOSSUS_HEART_SHARE);
      const placed = await writes.place(tile.board, tile.card, tile.orientation, tile.x, tile.y);
      const [after, builder, top] = await Promise.all([views.site(week), views.builder(player, week), views.top(week)]);
      const inTop = top.findIndex((p) => same(p.player, player));
      // Past the top ten the contract keeps no place: the indexer's, else the last among the builders until it has the tile.
      const place = inTop >= 0 ? inTop + 1 : ((await found(chain.indexer().colossusBuilders(week, { limit: 1, viewer: player })))?.own?.place ?? after.builders);
      // The gauge before: the site's as read before the tile (another builder's tile between the two reads counts in it).
      const before = site.stones;
      return {
        stones: placed.stones,
        before,
        after: placed.gauge,
        cells,
        tiers: COLOSSUS_TIERS.flatMap((tier, i) => (((after.tiers >> i) & 1) === 1 && ((site.tiers >> i) & 1) === 0 ? [tier.share] : [])),
        heartOpened: before < heart && placed.gauge >= heart,
        completed: placed.gauge >= cells,
        sealed: tilePlacedOf(placed.events)?.sealed.length ?? 0,
        mine: { tiles: builder.tiles, stones: builder.stones, place, builders: after.builders },
      };
    },

    async claim(_player, week) {
      const { cobbles } = await chain.writes().colossus.claim([week]);
      return { cobbles };
    },
  };
}
