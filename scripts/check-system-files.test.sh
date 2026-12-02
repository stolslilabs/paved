#!/usr/bin/env bash
# Tests of scripts/check-system-files.sh on fixture trees (no build). Usage: scripts/check-system-files.test.sh
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
check="$here/check-system-files.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0

# A fixture root: the real legacy files (so LEGACY matches), plus the file of the case.
fixture() {
    local root="$work/$1"
    mkdir -p "$root/contracts/src/systems"
    cp "$here"/../contracts/src/systems/*.cairo "$root/contracts/src/systems/"
    rm -f "$root/contracts/src/systems/faucet.cairo" "$root/contracts/src/systems/token.cairo"
    cat >"$root/contracts/src/systems/case.cairo"
    echo "$root"
}

expect() {
    local want="$1" label="$2" root="$3" pattern="${4:-}"
    local out status=0
    out="$("$check" "$root" 2>&1)" || status=$?
    if [[ "$want" == pass && $status -ne 0 ]] || [[ "$want" == fail && $status -eq 0 ]]; then
        echo "FAIL: $label (exit $status)"; echo "$out"; failures=$((failures + 1)); return
    fi
    if [[ -n "$pattern" ]] && ! grep -qF -- "$pattern" <<<"$out"; then
        echo "FAIL: $label: no '$pattern' in:"; echo "$out"; failures=$((failures + 1)); return
    fi
    echo "ok: $label"
}

expect pass "the repository passes" "$here/.."

root="$(fixture thin <<'CAIRO'
#[starknet::interface]
pub trait IThin<T> {
    fn claim(ref self: T, day: u32);
    fn five(
        ref self: T, a: felt252, b: u64,
    );
}

#[starknet::contract]
pub mod Thin {
    use crate::ports::{IPurseDispatcher, IPurseDispatcherTrait, PursePort};
    component!(path: RewardableComponent, storage: rewardable, event: RewardableEvent);

    #[abi(embed_v0)]
    impl RewardableImpl = RewardableComponent::RewardableImpl<ContractState>;

    #[constructor]
    fn constructor(ref self: ContractState, purse: ContractAddress) {
        self.purse.write(purse);
    }

    impl PurseRemote of crate::ports::PursePort<ContractState> {
        fn credit(ref self: ContractState, player: ContractAddress, amount: u64) {
            IPurseDispatcher { contract_address: self.purse.read() }.credit(player, amount);
        }
    }

    #[abi(embed_v0)]
    impl ThinImpl of super::IThin<ContractState> {
        fn claim(ref self: ContractState, day: u32) {
            // fn helper() { in a comment is not a function
            let _text = "fn helper() {";
            self.rewardable.claim(get_caller_address(), day);
        }
    }

    #[external(v0)]
    fn set_purse(ref self: ContractState, purse: ContractAddress) {
        self.purse.write(purse);
    }
}
CAIRO
)"
expect pass "entry points, embedded ABIs, the constructor, a port and declarations pass" "$root"

root="$(fixture helper <<'CAIRO'
#[starknet::contract]
pub mod Fat {
    #[abi(embed_v0)]
    impl FatImpl of super::IFat<ContractState> {
        fn claim(ref self: ContractState, day: u32) {
            self.pay(day);
        }
    }

    #[generate_trait]
    impl InternalImpl of InternalTrait {
        fn pay(ref self: ContractState, day: u32) {}
    }
}

fn reward_of(day: u32) -> u64 {
    25
}
CAIRO
)"
expect fail "an internal impl's function fails" "$root" "case.cairo:12: \`fn pay\`"
expect fail "a free function fails" "$root" "case.cairo:16: \`fn reward_of\`"

root="$(fixture visibility <<'CAIRO'
#[starknet::contract]
pub mod Fat {
    pub(crate) fn reward_of(day: u32) -> u64 {
        25
    }
    pub fn price_of(day: u32) -> u64 {
        25
    }
    pub(super) fn cap_of(day: u32) -> u64 {
        25
    }
    pub(crate) const fn limit_of(day: u32) -> u64 {
        25
    }
    #[generate_trait]
    pub(crate) impl InternalImpl of InternalTrait {
        fn pay(ref self: ContractState, day: u32) {}
    }
    #[abi(embed_v0)]
    pub(crate) impl FatImpl of super::IFat<ContractState> {
        fn claim(ref self: ContractState, day: u32) {}
    }
}
CAIRO
)"
for case in "3: \`fn reward_of\`" "6: \`fn price_of\`" "9: \`fn cap_of\`" "12: \`fn limit_of\`" "17: \`fn pay\`"; do
    expect fail "a helper of any visibility or qualifier fails (case.cairo:$case)" "$root" "case.cairo:$case"
done
out="$("$check" "$root" 2>&1 || true)"
if grep -qF "fn claim" <<<"$out"; then
    echo "FAIL: a pub(crate) embedded impl's entry point is reported"; echo "$out"; failures=$((failures + 1))
else
    echo "ok: a pub(crate) embedded impl's entry point passes"
fi

root="$(fixture notport <<'CAIRO'
#[starknet::contract]
pub mod Fat {
    impl Purse of PurseTrait<ContractState> {
        fn credit(ref self: ContractState) {}
    }
}
CAIRO
)"
expect fail "an impl of a trait not named <Name>Port fails" "$root" "\`fn credit\`"

root="$(fixture legacy </dev/null)"
printf '#[starknet::contract]\nmod Rewards {}\n' >"$root/contracts/src/systems/rewards.cairo"
expect fail "a legacy file that passes must leave LEGACY" "$root" "rewards.cairo passes now; remove it from LEGACY"

root="$(fixture gone </dev/null)"
rm "$root/contracts/src/systems/rewards.cairo"
expect fail "a legacy file that no longer exists must leave LEGACY" "$root" "rewards.cairo is in LEGACY but not in"

root="$(fixture looped <<'CAIRO'
#[starknet::contract]
pub mod Looped {
    #[abi(embed_v0)]
    impl LoopedImpl of super::ILooped<ContractState> {
        fn replay(ref self: ContractState, moves: Span<Move>) {
            let engine = self.engine_host.engine();
            engine.replay(board, moves);
            for move in moves {
                engine.build(*move);
                self.engine_host.engine().build(*move);
            }
            let mut i = 0;
            while i < 3 {
                IEngineLibraryDispatcher { class_hash }.discard(i);
                i += 1;
            }
        }
    }
}
CAIRO
)"
expect fail "a library call inside a for loop fails" "$root" "case.cairo:10: a library call inside a loop"
expect fail "a library call through a kept dispatcher inside a loop fails" "$root" "case.cairo:9: a library call inside a loop"
expect fail "a library call inside a while loop fails" "$root" "case.cairo:14: a library call inside a loop"
out="$("$check" "$root" 2>&1 || true)"
if grep -qE "case.cairo:(6|7):" <<<"$out"; then
    echo "FAIL: a call outside a loop is reported"; echo "$out"; failures=$((failures + 1))
else
    echo "ok: a library call outside a loop passes"
fi

root="$(fixture aliased <<'CAIRO'
#[starknet::contract]
pub mod Aliased {
    #[abi(embed_v0)]
    impl AliasedImpl of super::IAliased<ContractState> {
        fn replay(ref self: ContractState, moves: Span<Move>) {
            let engine = self.engine_host.engine();
            let dispatcher = engine;
            for move in moves {
                dispatcher.build(*move);
            }
            for move in moves { engine.build(*move); }
        }
    }
}
CAIRO
)"
expect fail "a library call through an alias of a dispatcher inside a loop fails" "$root" "case.cairo:9: a library call inside a loop"
expect fail "a library call on the opening line of a one-line loop fails" "$root" "case.cairo:11: a library call inside a loop"

if [[ $failures -ne 0 ]]; then
    echo "$failures failure(s)"
    exit 1
fi
echo "all cases pass"
