//! The crowned wonder's reads (#1198, C6; `docs/architecture/masterpiece.md`, "The crowned
//! wonder"): what a wonder's nine tiles hold, read from the structure state and from the forests'
//! registry `MasterpieceComponent` writes. No storage of their own, so a test bounds their cost on
//! any state it writes.
//!
//! - `crown`: a complete wonder crowned: `crown_of`, then each closed forest looked up in the
//!   registry the component writes (`mp_forests`, read here at the `Map`'s own address).
//! - `crown_of`: the best closed road or city on the nine tiles (the engine's points on its size),
//!   and the closed forests there, each once.
//! - `holds`: whether one of the nine tiles holds an area of a given structure.
//!
//! Their cost is bounded by the nine tiles (two reads each), the areas a tile holds, one
//! `Structures::find` an area (a chain of at most log2 of the structure's nodes, union by size)
//! and, for a crown, one registry read a forest: the tests `bounds::test_bound_*`.

use core::hash::HashStateTrait;
use core::pedersen::PedersenTrait;
use paved::store::StoreImpl;
use paved::structure::assessment::structure_points;
use paved::structure::record::{open_of, ref_of, size_of};
use paved::structure::state::{Structures, StructuresTrait};
use paved::structure::{oriented, tables};
use starknet::SyscallResultTrait;
use starknet::storage_access::{storage_address_from_base, storage_base_address_from_felt252};
use super::rules::{CITY, FOREST, ROAD, WONDER_POINTS, WONDER_TILES, better};

/// The base of `MasterpieceComponent`'s `mp_forests` (a component's storage is flat: its member's
/// name), `Map<(u32, u32), u32>`: the points plus 1 of a forest the engine scored, by game and
/// root.
pub const FORESTS_BASE: felt252 = selector!("mp_forests");

/// The address of `mp_forests`' entry `(game_id, root)`, as the `Map` computes it (Pedersen from
/// the base, then each key).
pub fn forest_address(game_id: u32, root: u32) -> felt252 {
    PedersenTrait::new(FORESTS_BASE).update(game_id.into()).update(root.into()).finalize()
}

/// The registry's entry of a forest: its points plus 1, 0 if the engine did not score it.
pub fn kept_forest(game_id: u32, root: u32) -> u32 {
    let base = storage_base_address_from_felt252(forest_address(game_id, root));
    let value = starknet::syscalls::storage_read_syscall(0, storage_address_from_base(base))
        .unwrap_syscall();
    value.try_into().unwrap()
}

/// A complete wonder at `(wx, wy)` crowned: its 900 points and 9 tiles, plus the points and size
/// of the best closed road, city or forest (a forest only if the engine scored it) with an area on
/// one of its nine tiles.
pub fn crown(game_id: u32, wx: u32, wy: u32, ref structures: Structures) -> (u32, u16) {
    let (mut best_points, mut best_size, forests) = crown_of(game_id, wx, wy, ref structures);
    for forest in forests {
        let (root, size) = forest;
        let kept = kept_forest(game_id, root);
        if kept != 0 && better(kept - 1, size, best_points, best_size) {
            best_points = kept - 1;
            best_size = size;
        }
    }
    (WONDER_POINTS + best_points, WONDER_TILES + best_size)
}

/// The best closed road or city with an area on one of the nine tiles of the wonder at `(wx, wy)`
/// (`(points, size)`, size 0: none), and the closed forests there (`(root, size)`, each once).
pub fn crown_of(
    game_id: u32, wx: u32, wy: u32, ref structures: Structures,
) -> (u32, u16, Array<(u32, u16)>) {
    let mut best_points: u32 = 0;
    let mut best_size: u16 = 0;
    let mut forests: Array<(u32, u16)> = array![];
    let mut seen: Array<u32> = array![];
    let mut cx = wx - 1;
    while cx != wx + 2 {
        let mut cy = wy - 1;
        while cy != wy + 2 {
            let (tile, refs) = StoreImpl::tile_at(game_id, cx, cy);
            let row = oriented::plan_row(tile.plan, tile.orientation);
            let mut count = oriented::start_count(row);
            let mut starts = oriented::starts(row);
            while count != 0 {
                let (_, area, rest) = oriented::next_start(starts);
                starts = rest;
                count -= 1;
                let category = tables::row_category(
                    oriented::area_row(tile.plan, tile.orientation, area),
                );
                if category != ROAD && category != CITY && category != FOREST {
                    continue;
                }
                let sid = ref_of(refs, area);
                if sid == 0 {
                    continue;
                }
                let (root, record) = structures.find(sid);
                if open_of(record) != 0 || contains(seen.span(), root) {
                    continue;
                }
                seen.append(root);
                let size = size_of(record);
                if category == FOREST {
                    forests.append((root, size));
                    continue;
                }
                let points = structure_points(category.into(), size.into(), record);
                if better(points, size, best_points, best_size) {
                    best_points = points;
                    best_size = size;
                }
            }
            cy += 1;
        }
        cx += 1;
    }
    (best_points, best_size, forests)
}

/// Whether one of the nine tiles of the wonder at `(wx, wy)` holds an area of `category` whose
/// structure's root is `root`.
pub fn holds(
    game_id: u32, wx: u32, wy: u32, root: u32, category: u8, ref structures: Structures,
) -> bool {
    let mut cx = wx - 1;
    while cx != wx + 2 {
        let mut cy = wy - 1;
        while cy != wy + 2 {
            let (tile, refs) = StoreImpl::tile_at(game_id, cx, cy);
            let row = oriented::plan_row(tile.plan, tile.orientation);
            let mut count = oriented::start_count(row);
            let mut starts = oriented::starts(row);
            while count != 0 {
                let (_, area, rest) = oriented::next_start(starts);
                starts = rest;
                count -= 1;
                let area_row = oriented::area_row(tile.plan, tile.orientation, area);
                if tables::row_category(area_row) != category {
                    continue;
                }
                let sid = ref_of(refs, area);
                if sid != 0 {
                    let (found, _) = structures.find(sid);
                    if found == root {
                        return true;
                    }
                }
            }
            cy += 1;
        }
        cx += 1;
    }
    false
}

fn contains(items: Span<u32>, item: u32) -> bool {
    for value in items {
        if *value == item {
            return true;
        }
    }
    false
}

/// The upper bound of `crown_of` and `holds` (`masterpiece.md`, "The crowned wonder", worst case):
/// a state written to the bounds, every read cold. The nine tiles are the plan with the most areas
/// of the categories read (the centre the wonder plan with the most); every area is a node at the
/// end of a chain of 9 parents, each on a page slot of its own (`find` reads a slot a step; union
/// by size bounds a chain to log2 of its nodes, 9 for 1,023, more nodes than a week's 85 tiles
/// hold), to a root of its own: closed, of 100 nodes, for `crown_of`; never the one `holds`
/// looks for, for `holds`. Each bound is printed with the reads of the registry a crown makes for
/// its forests.
#[cfg(test)]
mod bounds {
    use core::dict::{Felt252Dict, Felt252DictTrait};
    use core::testing::get_available_gas;
    use paved::constants::CENTER;
    use paved::models::tile::Tile;
    use paved::store::StoreImpl;
    use paved::structure::record::{add_ref, child_of, pack_slot, root_of, sid};
    use paved::structure::state::StructuresTrait;
    use paved::structure::{oriented, tables};
    use snforge_std::{ContractClassTrait, DeclareResultTrait, declare, interact_with_state};
    use super::super::rules::{CITY, FOREST, ROAD};
    use super::{crown, forest_address, holds};

    const GAME: u32 = 7;
    /// The parents of a chain: `find` reads 10 records from an area to its root.
    const DEPTH: u32 = 9;
    /// The first page of the chains' nodes (tile ids 20 and above), one node a page slot.
    const FIRST_KEY: u32 = 80;
    /// The roots' size: a closed city of more nodes overflows the engine's points (`u32`), so no
    /// board holds one; the size moves only the multiplier's few steps.
    const ROOT_SIZE: u16 = 100;
    /// The bounds measured (test profile, L2 gas) + 5 %, rounded up: a crown cold (its registry
    /// reads included) and on the move's cache, a check cold and on the cache (a road's, the
    /// dearest), 255 record slots missed (a move's most: 85 tiles, 3 slots each).
    const BOUND_CROWN: u128 = 159235229;
    const BOUND_CROWN_WARM: u128 = 31493905;
    const BOUND_CHECK: u128 = 73296894;
    const BOUND_CHECK_WARM: u128 = 9326291;
    const BOUND_SLOTS: u128 = 62882154;

    fn reads(category: u8, wanted: u8) -> bool {
        if wanted == 0 {
            category == ROAD || category == CITY || category == FOREST
        } else {
            category == wanted
        }
    }

    /// The areas of `plan` (North) of the category `wanted` (0: a road, a city or a forest).
    fn areas_of(plan: u8, wanted: u8) -> Array<u8> {
        let mut out: Array<u8> = array![];
        let row = oriented::plan_row(plan, 1);
        let mut count = oriented::start_count(row);
        let mut starts = oriented::starts(row);
        while count != 0 {
            let (_, area, rest) = oriented::next_start(starts);
            starts = rest;
            count -= 1;
            if reads(tables::row_category(oriented::area_row(plan, 1, area)), wanted) {
                out.append(area);
            }
        }
        out
    }

    /// The plan with the most areas of `wanted`, among `from` to `to`.
    fn richest(wanted: u8, from: u8, to: u8) -> u8 {
        let mut best: u8 = from;
        let mut most: u32 = 0;
        let mut plan = from;
        while plan <= to {
            let count = areas_of(plan, wanted).len();
            if count > most {
                most = count;
                best = plan;
            }
            plan += 1;
        }
        best
    }

    /// Writes the nine tiles round `(CENTER, CENTER)` and their chains, and each forest's root in
    /// the registry (scored, so the crown compares it); returns the forests' roots.
    fn write_worst(wanted: u8) -> Array<u32> {
        let ring = richest(wanted, 1, 19);
        let centre = richest(wanted, 18, 19);
        let store = StoreImpl::new();
        let mut records: Felt252Dict<u64> = Default::default();
        let mut keys: Array<u32> = array![];
        let mut next_key: u32 = FIRST_KEY;
        let mut forests: Array<u32> = array![];
        let mut tile_id: u32 = 1;
        let mut dx: u32 = 0;
        while dx != 3 {
            let mut dy: u32 = 0;
            while dy != 3 {
                let plan = if dx == 1 && dy == 1 {
                    centre
                } else {
                    ring
                };
                let mut refs: u128 = 0;
                let mut index: u8 = 0;
                for area in areas_of(plan, wanted) {
                    let forest = tables::row_category(oriented::area_row(plan, 1, area)) == FOREST;
                    // [Effect] The area's node, then 9 parents, each alone on its page slot
                    let leaf = sid(tile_id, index);
                    refs = add_ref(refs, area, leaf);
                    index += 1;
                    let mut node = leaf;
                    let mut step: u32 = 0;
                    while step != DEPTH {
                        let parent = next_key * 4;
                        next_key += 1;
                        records.insert(node.into(), child_of(root_of(1, 0), parent));
                        keys.append(node / 4);
                        node = parent;
                        step += 1;
                    }
                    records.insert(node.into(), root_of(ROOT_SIZE, 0));
                    keys.append(node / 4);
                    if forest {
                        forests.append(node);
                        let base = starknet::storage_access::storage_base_address_from_felt252(
                            forest_address(GAME, node),
                        );
                        starknet::syscalls::storage_write_syscall(
                            0, starknet::storage_access::storage_address_from_base(base), 1_001,
                        )
                            .unwrap();
                    }
                }
                let tile = Tile {
                    game_id: GAME,
                    id: tile_id,
                    plan,
                    orientation: 1,
                    x: CENTER - 1 + dx,
                    y: CENTER - 1 + dy,
                    owner: 0,
                };
                store.set_placed_tile(tile, refs);
                tile_id += 1;
                dy += 1;
            }
            dx += 1;
        }
        // [Effect] Every page slot written (a slot holds the records of 4 nodes)
        for key in keys {
            let first = key * 4;
            let word = pack_slot(
                records.get(first.into()),
                records.get((first + 1).into()),
                records.get((first + 2).into()),
                records.get((first + 3).into()),
            );
            store.set_structure_slot(GAME, key / 4, (key % 4).try_into().unwrap(), word);
        }
        forests
    }

    /// A contract of the least code (the VRF stand-in), whose storage the bounds write: the
    /// structure state lives under the node `paved` of whichever contract reads it.
    fn contract() -> starknet::ContractAddress {
        let class = declare("FixedVrfProvider").unwrap().contract_class();
        let (address, _) = class.deploy(@array![0]).unwrap();
        address
    }

    #[test]
    fn test_bound_crown() {
        interact_with_state(
            contract(),
            || {
                let forests = write_worst(0);
                let mut structures = StructuresTrait::new(GAME);
                let before = get_available_gas();
                let (points, size) = crown(GAME, CENTER, CENTER, ref structures);
                let gas = before - get_available_gas();
                // [Check] Crowned by a structure of the roots' size; every forest of the registry
                // (each scored, 1,000 points) read and compared on the way
                assert!(points > 900 + 1_000);
                assert_eq!(size, 9 + ROOT_SIZE);
                // [Compute] Again on the move's cache: the tiles and the registry read again
                let before = get_available_gas();
                crown(GAME, CENTER, CENTER, ref structures);
                let warm = before - get_available_gas();
                println!("GAS bound_crown: {}; warm {}; {} forests", gas, warm, forests.len());
                assert!(gas <= BOUND_CROWN && warm <= BOUND_CROWN_WARM);
                // [Check] A laid tile closes at most this many roads, cities and forests
                println!("GAS bound_areas: {}", areas_of(richest(0, 1, 19), 0).len());
            },
        );
    }

    /// The registry is read where `MasterpieceComponent`'s `Map` writes it.
    #[test]
    fn test_forest_address_is_the_maps() {
        let expected = snforge_std::map_entry_address(
            selector!("mp_forests"), array![7, 4321].span(),
        );
        assert_eq!(forest_address(7, 4321), expected);
    }

    fn bound_holds(category: u8) {
        interact_with_state(
            contract(),
            || {
                write_worst(category);
                let mut structures = StructuresTrait::new(GAME);
                let before = get_available_gas();
                assert!(!holds(GAME, CENTER, CENTER, 1, category, ref structures));
                let gas = before - get_available_gas();
                let before = get_available_gas();
                holds(GAME, CENTER, CENTER, 1, category, ref structures);
                let warm = before - get_available_gas();
                println!("GAS bound_check_{}: {}; warm {}", category, gas, warm);
                assert!(gas <= BOUND_CHECK && warm <= BOUND_CHECK_WARM);
            },
        );
    }

    /// 255 record slots missed by the cache, as `Structures::find` misses them (the slot read,
    /// its four records unpacked into the cache, the slot marked loaded): one root on each of 255
    /// page slots, each found once on a fresh cache. A move's most: 85 tiles, 3 slots each.
    #[test]
    fn test_bound_slot_read() {
        interact_with_state(
            contract(),
            || {
                let store = StoreImpl::new();
                let mut key: u32 = 0;
                while key != 255 {
                    let word = pack_slot(root_of(1, 0), 0, 0, 0);
                    store
                        .set_structure_slot(GAME, 1 + key / 4, (key % 4).try_into().unwrap(), word);
                    key += 1;
                }
                let mut structures = StructuresTrait::new(GAME);
                let before = get_available_gas();
                let mut key: u32 = 0;
                while key != 255 {
                    let (root, _) = structures.find(16 + key * 4);
                    assert_eq!(root, 16 + key * 4);
                    key += 1;
                }
                let gas = before - get_available_gas();
                println!("GAS bound_slot_reads_255: {}", gas);
                assert!(gas <= BOUND_SLOTS);
            },
        );
    }

    /// The check of a road (category 2), the dearest.
    #[test]
    fn test_bound_check_road() {
        bound_holds(ROAD);
    }

    #[test]
    fn test_bound_check_city() {
        bound_holds(CITY);
    }

    #[test]
    fn test_bound_check_forest() {
        bound_holds(FOREST);
    }
}
