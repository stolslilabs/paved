use core::num::traits::Sqrt;
use core::testing::get_available_gas;

#[inline(never)]
fn by_sqrt(xp: u32) -> u16 {
    let q: u64 = 2 * xp.into() / 100;
    let root: u64 = (4 * q + 1).sqrt().into();
    ((root + 1) / 2).try_into().unwrap()
}

#[inline(never)]
fn floor_of(level: u16) -> u32 {
    match level {
        0 => 0,
        1 => 0,
        2 => 100,
        3 => 300,
        4 => 600,
        5 => 1000,
        6 => 1500,
        7 => 2100,
        8 => 2800,
        9 => 3600,
        10 => 4500,
        11 => 5500,
        12 => 6600,
        13 => 7800,
        14 => 9100,
        15 => 10500,
        16 => 12000,
        17 => 13600,
        18 => 15300,
        19 => 17100,
        20 => 19000,
        _ => 0xffffffff,
    }
}

#[inline(never)]
fn by_table(xp: u32) -> u16 {
    // binary search on [1, 20]: highest L with floor(L) <= xp
    let mut lo: u16 = 1;
    let mut hi: u16 = 21;
    while hi - lo > 1 {
        let mid = (lo + hi) / 2;
        if floor_of(mid) <= xp {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    lo
}

#[test]
fn bench_level_of() {
    let xps = array![0_u32, 99, 100, 4499, 4500, 9100, 18999, 19000];
    let mut s: u128 = 0;
    let mut t: u128 = 0;
    for xp in xps.span() {
        let a = get_available_gas();
        let l1 = by_sqrt(*xp);
        let b = get_available_gas();
        let l2 = by_table(*xp);
        let c = get_available_gas();
        assert_eq!(l1, l2);
        s += a - b;
        t += b - c;
    }
    println!("sqrt {} table {}", s, t);
}
