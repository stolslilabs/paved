//! Skin component (#1181, A3; in `Avatar` since #1182, A4): the skins of the tile plans (cobbles
//! v1, part 3, `docs/architecture/cobbles-v1.md`, 5). The owner prices the skin of a plan in a
//! theme; the player buys it for itself with cobbles (`Purse` port: remote in `Avatar`, one call
//! to `Account`), once, and sets which owned skin is active for each of the 19 plans in one write.
//! The tier gate of v1 (`Rewards.tier`, #642) left with A4: the plan removes the tiers with
//! `Rewards`.
//!
//! Storage: `skin_prices`, `skins`, `active_skins`.

#[starknet::component]
pub mod SkinComponent {
    use paved::ports::access::AccessPort;
    use paved::ports::purse::PursePort;
    use paved::purse::errors;
    use paved::skins::packing::{
        PLANS, SKIN_PRICE_MAX, SKIN_PRICE_MIN, active_themes, byte_unit, skin_bit,
    };
    use starknet::get_caller_address;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};

    #[storage]
    pub struct Storage {
        /// The price in cobbles of the skin of a plan in a
        /// theme, key `(theme, plan)`; 0: not for sale; written by `set_skin_price`.
        pub skin_prices: Map<(u8, u8), u8>,
        /// The skins a player owns in a theme, key `(player_id, theme)`: bit `p` is the skin of
        /// plan `p` (1 to 19); written by `buy_skin`.
        pub skins: Map<(felt252, u8), u32>,
        /// The theme active for each plan of a player (`paved::skins::packing::active_word`);
        /// written by `set_skins`.
        pub active_skins: Map<felt252, felt252>,
    }

    /// The reason of a skin's spend (`CobblesSpent.reason`).
    pub const SKIN_REASON: felt252 = 'SKIN';

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        SkinPriced: SkinPriced,
        SkinBought: SkinBought,
        SkinsActivated: SkinsActivated,
    }

    /// The price of a skin set by the owner (`cobbles` 0: withdrawn from sale).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct SkinPriced {
        #[key]
        pub theme: u8,
        #[key]
        pub plan: u8,
        pub cobbles: u8,
    }

    /// A skin bought by the player for itself: `cobbles` its price, `balance` the player's cobbles
    /// after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct SkinBought {
        #[key]
        pub player_id: felt252,
        pub theme: u8,
        pub plan: u8,
        pub cobbles: u8,
        pub balance: u64,
    }

    /// The player's active skins after a `set_skins`: the whole packed word
    /// (`paved::skins::packing::active_word`, the theme of plan `p` in byte `p - 1`).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct SkinsActivated {
        #[key]
        pub player_id: felt252,
        pub active: felt252,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Access: AccessPort<TContractState>,
        impl Purse: PursePort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Prices the skin of `plan` (1 to 19) in `theme` (1 to 255), owner only: 50 to 100
        /// cobbles, or 0 to withdraw it from sale. Emits `SkinPriced`.
        #[inline(always)]
        fn set_skin_price(
            ref self: ComponentState<TContractState>, theme: u8, plan: u8, cobbles: u8,
        ) {
            // [Check] The owner, a theme, a plan, a price in bounds or 0
            Access::assert_owner(self.get_contract());
            assert(theme != 0 && plan != 0 && plan <= PLANS, errors::INVALID_SKIN);
            assert(
                cobbles == 0 || (cobbles >= SKIN_PRICE_MIN && cobbles <= SKIN_PRICE_MAX),
                errors::INVALID_COBBLES,
            );
            // [Effect] The price
            self.skin_prices.write((theme, plan), cobbles);
            self.emit(SkinPriced { theme, plan, cobbles });
        }

        /// The caller buys the skin of `plan` in `theme` for itself, once, for its price in
        /// cobbles. Emits `SkinBought` (and `Account` its `CobblesSpent`).
        #[inline(always)]
        fn buy_skin(ref self: ComponentState<TContractState>, theme: u8, plan: u8) {
            let player_id: felt252 = get_caller_address().into();
            // [Check] A skin on sale (an id never priced has price 0), not owned
            let price = self.skin_prices.read((theme, plan));
            assert(price != 0, errors::SKIN_NOT_FOR_SALE);
            let owned = self.skins.read((player_id, theme));
            let flag = skin_bit(plan);
            assert(owned & flag == 0, errors::SKIN_OWNED);
            // [Effect] The skin owned
            self.skins.write((player_id, theme), owned | flag);
            // [Interaction] Its price spent (`Purse` port; reverts on a short balance, and the
            // purchase with it)
            let mut contract = self.get_contract_mut();
            let balance = Purse::spend(ref contract, player_id, price.into(), SKIN_REASON);
            self.emit(SkinBought { player_id, theme, plan, cobbles: price, balance });
        }

        /// The caller sets the active theme of each `(plan, theme)` it names: theme 0 always, any
        /// other only if it owns that skin; one write for the batch. Emits `SkinsActivated`.
        #[inline(always)]
        fn set_skins(ref self: ComponentState<TContractState>, changes: Span<(u8, u8)>) {
            let player_id: felt252 = get_caller_address().into();
            // The active word in halves: plans 1 to 16 in the low `u128`, 17 to 19 in the high one
            let word: u256 = self.active_skins.read(player_id).into();
            let mut low = word.low;
            let mut high = word.high;
            // The owned word of a theme is read once per theme named.
            let mut known: Array<(u8, u32)> = array![];
            for (plan, theme) in changes {
                let plan = *plan;
                let theme = *theme;
                // [Check] A plan 1 to 19, the theme the default or owned
                assert(plan != 0 && plan <= PLANS, errors::INVALID_SKIN);
                if theme != 0 {
                    let mut owned: Option<u32> = None;
                    for (seen, held) in known.span() {
                        if *seen == theme {
                            owned = Some(*held);
                        }
                    }
                    let owned = match owned {
                        Some(held) => held,
                        None => {
                            let held = self.skins.read((player_id, theme));
                            known.append((theme, held));
                            held
                        },
                    };
                    assert(owned & skin_bit(plan) != 0, errors::SKIN_NOT_OWNED);
                }
                // [Effect] The plan's byte, in order (the last change of a plan wins)
                let unit = byte_unit(plan);
                let theme: u128 = theme.into();
                if plan <= 16 {
                    low = low - (low / unit % 256) * unit + theme * unit;
                } else {
                    high = high - (high / unit % 256) * unit + theme * unit;
                }
            }
            // [Effect] One write for the batch
            let active: felt252 = u256 { low, high }.try_into().unwrap();
            self.active_skins.write(player_id, active);
            self.emit(SkinsActivated { player_id, active });
        }

        #[inline(always)]
        fn skin_price(self: @ComponentState<TContractState>, theme: u8, plan: u8) -> u8 {
            self.skin_prices.read((theme, plan))
        }

        #[inline(always)]
        fn skins(self: @ComponentState<TContractState>, player_id: felt252, theme: u8) -> u32 {
            self.skins.read((player_id, theme))
        }

        #[inline(always)]
        fn active_skins(self: @ComponentState<TContractState>, player_id: felt252) -> Array<u8> {
            active_themes(self.active_skins.read(player_id))
        }
    }
}
