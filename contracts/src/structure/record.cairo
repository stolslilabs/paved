//! Structure records and record pages (phase P5, PR P5-4).
//!
//! A record is the node of the union-find that holds a structure (a connected set of tile areas of
//! one category). It is created for a node only when the node founds a structure, and it is named
//! by its structure id `sid = tile_id * 16 + record_index`, where `record_index` is the rank of the
//! founding area among the areas of its plan that have moves (`tables::record_index`). The id says
//! where the record lives without reading the tile: page of `tile_id`, slot `record_index / 4`,
//! position `record_index % 4`. Tile ids stay below 256 (`tile_count` is a `u8` in storage), so an
//! id fits in 12 bits, and 0 is no structure.
//!
//! Record, 48 bits (low bits first):
//!
//! | Bits | Field | Meaning |
//! |---|---|---|
//! | 0..12 | `parent` | `sid` of the parent; 0 for a root |
//! | 12..22 | `size` | nodes of the structure (a root only) |
//! | 22..32 | `open` | half-edges of its nodes that point to an empty position (a root only) |
//! | 32..40 | dead | since D-18: the low byte of the role bitmap of the characters on a root before
//! |  |  | D-18 (roles 1..=7, bits 1..=7). Never read; a founded record or a root rebuilt by a
//! union |  |  | is written with 0 there (D-17: kept, not reused) |
//! | 40..48 | `marks` | A6: the areas of the structure that carry a mark (`tables::row_mark` not
//! 0), a |  |  | root only. A node adds 1 when it founds or joins; a union adds the roots' counts |
//!
//! The marks take the high byte of the old `chars`, which no role ever used (roles stopped at 7):
//! a record written before D-18 reads 0 marks there, the right value, and the low byte, where a
//! pre-D-18 open structure may still hold role bits, stays dead (`tile-properties.md`).
//!
//! Refs (`u128`, kept in the high bits of the tile's slot): for each area 1..=9 of a placed tile,
//! 12 bits at `12 (area - 1)`, the structure id the node was given when the tile was placed; 0 for
//! an area without moves. `find` from there gives the current root.
//!
//! Page slot (`felt252`): four records, two in each 128-bit half (positions 0 and 1 in the low
//! half, 2 and 3 in the high half, 48 bits apart). A plan has at most 8 areas with moves, so a page
//! is one slot, or two for the plans of more than 4 such areas (the three crossings `sfrfrf*`).

// Constants

pub const RECORDS_PER_SLOT: u8 = 4;
pub const MAX_PARENT: u16 = 0xfff;
pub const MAX_SIZE: u16 = 0x3ff;
pub const MAX_OPEN: u16 = 0x3ff;
pub const MAX_MARKS: u8 = 0xff;

const TWO_POW_12: u64 = 0x1000;
const TWO_POW_22: u64 = 0x400000;
const TWO_POW_40: u64 = 0x10000000000;
const TWO_POW_48: u128 = 0x1000000000000;
const TWO_POW_128: felt252 = 0x100000000000000000000000000000000;
const MASK_10: u64 = 0x3ff;
const OPEN_MASK: u64 = 0xffc00000;
const MASK_12: u64 = 0xfff;
const MASK_8: u64 = 0xff;
const MASK_48: u128 = 0xffffffffffff;
const MASK_12_U128: u128 = 0xfff;

pub mod errors {
    pub const OUT_OF_RANGE: felt252 = 'Record: out of range';
    pub const INVALID_AREA: felt252 = 'Record: invalid area';
    pub const NOT_OPEN: felt252 = 'Record: no open half-edge';
}

#[derive(Copy, Drop, Debug, PartialEq)]
pub struct Record {
    pub parent: u16,
    pub size: u16,
    pub open: u16,
    pub marks: u8,
}

#[generate_trait]
pub impl RecordImpl of RecordTrait {
    /// The record of a node that founds a structure.
    #[inline(always)]
    fn found(open: u16) -> Record {
        Record { parent: 0, size: 1, open, marks: 0 }
    }

    #[inline(always)]
    fn is_root(self: Record) -> bool {
        self.parent == 0
    }

    /// Returns whether the structure is closed: no half-edge of it points to an empty position.
    #[inline(always)]
    fn is_closed(self: Record) -> bool {
        self.open == 0
    }

    /// Packs the record in its 48 bits.
    #[inline(always)]
    fn pack(self: Record) -> u64 {
        assert(self.parent <= MAX_PARENT, errors::OUT_OF_RANGE);
        assert(self.size <= MAX_SIZE && self.open <= MAX_OPEN, errors::OUT_OF_RANGE);
        self.parent.into()
            + self.size.into() * TWO_POW_12
            + self.open.into() * TWO_POW_22
            + self.marks.into() * TWO_POW_40
    }

    /// Unpacks a record from its 48 bits (higher bits and the dead byte are ignored).
    #[inline(always)]
    fn unpack(value: u64) -> Record {
        Record {
            parent: (value & MASK_12).try_into().unwrap(),
            size: ((value / TWO_POW_12) & MASK_10).try_into().unwrap(),
            open: ((value / TWO_POW_22) & MASK_10).try_into().unwrap(),
            marks: ((value / TWO_POW_40) & MASK_8).try_into().unwrap(),
        }
    }
}

// Packed records: the hot path of a move works on the 48 bits (and the cache's flag above them)
// without unpacking, every field read being one constant-shift read.

/// One half-edge in the `open` field of a packed record.
pub const OPEN_ONE: u64 = TWO_POW_22;

/// The packed record of a node that founds a structure.
#[inline(always)]
pub fn founded(open: u16) -> u64 {
    assert(open <= MAX_OPEN, errors::OUT_OF_RANGE);
    TWO_POW_12 + open.into() * TWO_POW_22
}

/// The packed record of a root without marks (its dead bits 0).
#[inline(always)]
pub fn root_of(size: u16, open: u16) -> u64 {
    assert(size <= MAX_SIZE && open <= MAX_OPEN, errors::OUT_OF_RANGE);
    size.into() * TWO_POW_12 + open.into() * TWO_POW_22
}

#[inline(always)]
pub fn parent_of(record: u64) -> u32 {
    (record & MASK_12).try_into().unwrap()
}

#[inline(always)]
pub fn size_of(record: u64) -> u16 {
    ((record / TWO_POW_12) & MASK_10).try_into().unwrap()
}

#[inline(always)]
pub fn open_of(record: u64) -> u16 {
    ((record / TWO_POW_22) & MASK_10).try_into().unwrap()
}

/// A root record that one more node joins, with `open` half-edges to empty positions and `marks`
/// (packed, `node_marks`).
#[inline(always)]
pub fn grow(record: u64, open: u16, marks: u64) -> u64 {
    assert(size_of(record) < MAX_SIZE, errors::OUT_OF_RANGE);
    assert(open_of(record) + open <= MAX_OPEN, errors::OUT_OF_RANGE);
    let record = record + TWO_POW_12 + open.into() * TWO_POW_22;
    if marks == 0 {
        return record;
    }
    add_marks(record, marks)
}

/// The `marks` field of a packed record, in place: a mask reads whether it is 0 without a shift.
pub const MARKS_BITS: u64 = 0xff0000000000;
/// One mark in the `marks` field of a packed record.
pub const MARK_ONE: u64 = TWO_POW_40;

/// The marks of a node of area row `row` (oriented or not), packed: one if the area has a mark,
/// whatever its kind, else 0. One comparison: the mark is the highest field of the row.
#[inline(always)]
pub fn node_marks(row: u128) -> u64 {
    if row >= paved::structure::tables::MARK_ROW {
        MARK_ONE
    } else {
        0
    }
}

/// The marks of a packed record.
#[inline(always)]
pub fn marks_of(record: u64) -> u8 {
    ((record / TWO_POW_40) & MASK_8).try_into().unwrap()
}

/// A record with `marks` (packed, in place) more marks.
#[inline(always)]
pub fn add_marks(record: u64, marks: u64) -> u64 {
    assert(marks <= MARKS_BITS, errors::OUT_OF_RANGE);
    let total: u16 = marks_of(record).into() + marks_of(marks).into();
    assert(total <= MAX_MARKS.into(), errors::OUT_OF_RANGE);
    record + marks
}

/// A root record that now points at `parent` (its other fields stay, unread).
#[inline(always)]
pub fn child_of(record: u64, parent: u32) -> u64 {
    assert(parent_of(record) == 0 && parent <= MAX_PARENT.into(), errors::OUT_OF_RANGE);
    record + parent.into()
}

/// One open half-edge of a root closes.
#[inline(always)]
pub fn close_one(record: u64) -> u64 {
    assert(record & OPEN_MASK != 0, errors::NOT_OPEN);
    record - OPEN_ONE
}

/// The structure id of the record `index` of a tile.
#[inline(always)]
pub fn sid(tile_id: u32, index: u8) -> u32 {
    tile_id * 16 + index.into()
}

/// The tile of a structure id.
#[inline(always)]
pub fn tile_of(sid: u32) -> u32 {
    sid / 16
}

/// The page slot of a structure id (0 or 1).
#[inline(always)]
pub fn slot_of(sid: u32) -> u8 {
    ((sid % 16) / RECORDS_PER_SLOT.into()).try_into().unwrap()
}

/// `2^(12 (area - 1))`, the position of the ref of an area in the refs of a tile.
#[inline(always)]
fn ref_shift(area: u8) -> u128 {
    match area {
        1 => 0x1,
        2 => 0x1000,
        3 => 0x1000000,
        4 => 0x1000000000,
        5 => 0x1000000000000,
        6 => 0x1000000000000000,
        7 => 0x1000000000000000000,
        8 => 0x1000000000000000000000,
        9 => 0x1000000000000000000000000,
        _ => {
            assert(false, errors::INVALID_AREA);
            0
        },
    }
}

/// The structure id that the node of `area` (1..=9) was given at placement; 0 for none.
#[inline(always)]
pub fn ref_of(refs: u128, area: u8) -> u32 {
    ((refs / ref_shift(area)) & MASK_12_U128).try_into().unwrap()
}

/// Returns `refs` with the structure id `sid` added for `area` (1..=9), which had none.
#[inline(always)]
pub fn add_ref(refs: u128, area: u8, sid: u32) -> u128 {
    let sid: u128 = sid.into();
    assert(sid <= MASK_12_U128, errors::OUT_OF_RANGE);
    refs + sid * ref_shift(area)
}

/// Returns `refs` with the structure id of the node of `area` (1..=9) set to `sid`.
#[inline(always)]
pub fn with_ref(refs: u128, area: u8, sid: u32) -> u128 {
    let sid: u128 = sid.into();
    assert(sid <= MASK_12_U128, errors::OUT_OF_RANGE);
    let shift = ref_shift(area);
    let old = (refs / shift) & MASK_12_U128;
    refs - old * shift + sid * shift
}

/// Packs four packed records in a page slot, position 0 first.
pub fn pack_slot(r0: u64, r1: u64, r2: u64, r3: u64) -> felt252 {
    let low: u128 = r0.into() + r1.into() * TWO_POW_48;
    let high: u128 = r2.into() + r3.into() * TWO_POW_48;
    low.into() + high.into() * TWO_POW_128
}

/// Unpacks the four packed records of a page slot, position 0 first.
pub fn unpack_slot(word: felt252) -> (u64, u64, u64, u64) {
    let word: u256 = word.into();
    (
        (word.low & MASK_48).try_into().unwrap(),
        ((word.low / TWO_POW_48) & MASK_48).try_into().unwrap(),
        (word.high & MASK_48).try_into().unwrap(),
        ((word.high / TWO_POW_48) & MASK_48).try_into().unwrap(),
    )
}

#[cfg(test)]
mod tests {
    use super::{
        MAX_OPEN, MAX_PARENT, MAX_SIZE, Record, RecordTrait, pack_slot, ref_of, sid, slot_of,
        tile_of, unpack_slot, with_ref,
    };

    #[test]
    fn test_record_refs_round_trip() {
        let mut refs: u128 = 0;
        let mut area: u8 = 1;
        while area <= 9 {
            refs = with_ref(refs, area, 0xfff - area.into());
            area += 1;
        }
        assert(refs < 0x1000000000000000000000000000, 'Record: refs above 108 bits');
        let mut area: u8 = 1;
        while area <= 9 {
            assert_eq!(ref_of(refs, area), 0xfff - area.into());
            area += 1;
        }
        let refs = with_ref(refs, 5, 0x10);
        assert_eq!(ref_of(refs, 4), 0xfff - 4);
        assert_eq!(ref_of(refs, 5), 0x10);
        assert_eq!(ref_of(refs, 6), 0xfff - 6);
    }

    #[test]
    #[should_panic(expected: ('Record: out of range',))]
    fn test_record_ref_out_of_range() {
        with_ref(0, 1, 0x1000);
    }

    #[test]
    #[should_panic(expected: ('Record: invalid area',))]
    fn test_record_ref_invalid_area() {
        ref_of(0, 10);
    }

    #[test]
    fn test_record_pack_round_trip() {
        let records = array![
            Record { parent: 0, size: 1, open: 0, marks: 0 },
            Record { parent: MAX_PARENT, size: MAX_SIZE, open: MAX_OPEN, marks: 0xff },
            Record { parent: 0x123, size: 0x2aa, open: 0x155, marks: 0x81 }, RecordTrait::found(7),
        ];
        for record in records {
            let packed = record.pack();
            assert(packed < 0x1000000000000, 'Record: more than 48 bits');
            assert_eq!(RecordTrait::unpack(packed), record);
        }
    }

    #[test]
    #[should_panic(expected: ('Record: out of range',))]
    fn test_record_pack_size_out_of_range() {
        Record { parent: 0, size: MAX_SIZE + 1, open: 0, marks: 0 }.pack();
    }

    #[test]
    #[should_panic(expected: ('Record: out of range',))]
    fn test_record_pack_parent_out_of_range() {
        Record { parent: MAX_PARENT + 1, size: 1, open: 0, marks: 0 }.pack();
    }

    #[test]
    fn test_record_page_slot_round_trip() {
        let r0 = Record { parent: 0, size: 3, open: 2, marks: 0x2 }.pack();
        let r1 = Record { parent: MAX_PARENT, size: MAX_SIZE, open: MAX_OPEN, marks: 0xff }.pack();
        let r2 = Record { parent: 0x45, size: 1, open: 0, marks: 0 }.pack();
        let r3 = Record { parent: MAX_PARENT, size: MAX_SIZE, open: MAX_OPEN, marks: 0xff }.pack();
        let word = pack_slot(r0, r1, r2, r3);
        assert_eq!(unpack_slot(word), (r0, r1, r2, r3));
        assert_eq!(unpack_slot(pack_slot(0, 0, 0, r3)), (0, 0, 0, r3));
        assert_eq!(unpack_slot(0), (0, 0, 0, 0));
    }

    #[test]
    fn test_record_packed_helpers() {
        let record = super::founded(3);
        assert_eq!(RecordTrait::unpack(record), RecordTrait::found(3));
        let record = super::close_one(record);
        assert_eq!(super::open_of(record), 2);
        let root = super::root_of(5, 0);
        assert_eq!(RecordTrait::unpack(root), Record { parent: 0, size: 5, open: 0, marks: 0 });
        assert_eq!(super::size_of(root), 5);
        let child = super::child_of(root, 0x123);
        assert_eq!(super::parent_of(child), 0x123);
        assert_eq!(RecordTrait::unpack(child).size, 5);
    }

    /// A6: a node with a mark adds one to its structure; a pre-D-18 role bitmap (bits 32..40) is
    /// not read as marks.
    #[test]
    fn test_record_marks() {
        let row_with_shield: u128 = 0x2000000000000000000000000001b09b;
        assert_eq!(super::node_marks(0x1b09b), 0);
        assert_eq!(super::node_marks(row_with_shield), super::MARK_ONE);
        let record = super::founded(1) + super::node_marks(row_with_shield);
        assert_eq!(super::marks_of(record), 1);
        let record = super::grow(record, 2, super::MARK_ONE);
        assert_eq!(RecordTrait::unpack(record), Record { parent: 0, size: 2, open: 3, marks: 2 });
        let record = super::grow(record, 0, 0);
        assert_eq!(super::marks_of(record), 2);
        // Two role bits (3 and 6) that a structure kept from before D-18, in the dead byte
        let legacy = super::root_of(4, 1) + 0x48 * 0x100000000;
        assert_eq!(super::marks_of(legacy), 0);
        assert_eq!(RecordTrait::unpack(legacy).marks, 0);
    }

    #[test]
    #[should_panic(expected: ('Record: out of range',))]
    fn test_record_marks_out_of_range() {
        let full = super::root_of(1, 1) + super::MARKS_BITS;
        super::grow(full, 0, super::MARK_ONE);
    }

    #[test]
    #[should_panic(expected: ('Record: no open half-edge',))]
    fn test_record_close_one_without_open() {
        super::close_one(super::root_of(2, 0));
    }

    #[test]
    fn test_record_ids() {
        assert_eq!(sid(1, 0), 16);
        assert_eq!(sid(255, 7), 4087);
        assert_eq!(tile_of(sid(38, 5)), 38);
        assert_eq!(slot_of(sid(38, 3)), 0);
        assert_eq!(slot_of(sid(38, 4)), 1);
        assert_eq!(slot_of(sid(38, 7)), 1);
    }
}
