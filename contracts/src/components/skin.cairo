//! Skin component (#1181, A3): the skins of the tile plans (cobbles v1, part 3,
//! `docs/architecture/cobbles-v1.md`, 5), moved from `systems/setup.cairo` with no change of
//! behaviour. The owner prices the skin of a plan in a theme, and may reserve it to a tier of
//! that plan (`Rewards.tier`, #642; `Rewards` port); the player buys it for itself with cobbles
//! (`Ledger` port), once, and sets which owned skin is active for each of the 19 plans in one
//! write.
//!
//! Storage, flat: `skin_prices`, `skins`, `active_skins` and `skin_tiers`, the names `Setup`
//! stored them under. Its events are `Setup`'s (emitted on the contract): its own `Event` is empty
//! until #1182 (A4).

#[starknet::component]
pub mod SkinComponent {
    use paved::ports::access::AccessPort;
    use paved::ports::ledger::LedgerPort;
    use paved::ports::rewards::RewardsPort;
    use paved::skins::packing::{
        PLANS, SKIN_PRICE_MAX, SKIN_PRICE_MIN, active_themes, byte_unit, skin_bit,
    };
    use paved::systems::setup::Setup::{
        Event as SetupEvent, SkinBought, SkinPriced, SkinTierSet, SkinsActivated, errors,
    };
    use starknet::event::EventEmitter;
    use starknet::get_caller_address;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};

    #[storage]
    pub struct Storage {
        /// Cobbles v1, part 3 (appended, P-42). The price in cobbles of the skin of a plan in a
        /// theme, key `(theme, plan)`; 0: not for sale; written by `set_skin_price`.
        pub skin_prices: Map<(u8, u8), u8>,
        /// The skins a player owns in a theme, key `(player_id, theme)`: bit `p` is the skin of
        /// plan `p` (1 to 19); written by `buy_skin`.
        pub skins: Map<(felt252, u8), u32>,
        /// The theme active for each plan of a player (`paved::skins::packing::active_word`);
        /// written by `set_skins`.
        pub active_skins: Map<felt252, felt252>,
        /// #642 (appended, P-42). The tier a skin needs, key `(theme, plan)`; 0: none; written by
        /// `set_skin_tier`.
        pub skin_tiers: Map<(u8, u8), u8>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {}

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Access: AccessPort<TContractState>,
        impl Ledger: LedgerPort<TContractState>,
        impl Rewards: RewardsPort<TContractState>,
        +EventEmitter<TContractState, SetupEvent>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Prices the skin of `plan` (1 to 19) in `theme` (1 to 255), owner only: 50 to 100
        /// cobbles, or 0 to withdraw it from sale. Emits `SkinPriced`.
        #[inline(always)]
        fn set_skin_price(
            ref self: ComponentState<TContractState>, theme: u8, plan: u8, cobbles: u8,
        ) {
            // [Check] The owner, a theme, a plan, a price in bounds or 0
            let mut contract = self.get_contract_mut();
            Access::assert_owner(@contract);
            assert(theme != 0 && plan != 0 && plan <= PLANS, errors::INVALID_SKIN);
            assert(
                cobbles == 0 || (cobbles >= SKIN_PRICE_MIN && cobbles <= SKIN_PRICE_MAX),
                errors::INVALID_COBBLES,
            );
            // [Effect] The price
            self.skin_prices.write((theme, plan), cobbles);
            contract.emit(SkinPriced { theme, plan, cobbles });
        }

        /// The caller buys the skin of `plan` in `theme` for itself, once, for its price in
        /// cobbles. Emits `SkinBought`.
        #[inline(always)]
        fn buy_skin(ref self: ComponentState<TContractState>, theme: u8, plan: u8) {
            let player_id: felt252 = get_caller_address().into();
            // [Check] A skin on sale (an id never priced has price 0), not owned, affordable
            let price = self.skin_prices.read((theme, plan));
            assert(price != 0, errors::SKIN_NOT_FOR_SALE);
            let owned = self.skins.read((player_id, theme));
            let flag = skin_bit(plan);
            assert(owned & flag == 0, errors::SKIN_OWNED);
            let mut contract = self.get_contract_mut();
            // [Check] The tier of the plan, for a skin reserved to one (#642)
            let min_tier = self.skin_tiers.read((theme, plan));
            if min_tier != 0 {
                let tier = Rewards::tier(@contract, player_id, plan);
                assert(tier >= min_tier, errors::TIER_TOO_LOW);
            }
            let mut account = Ledger::account(@contract, player_id);
            assert(account.cobbles >= price.into(), errors::NOT_ENOUGH_COBBLES);

            // [Effect] The cobbles spent and the skin owned, in one transaction
            account.cobbles -= price.into();
            Ledger::set_account(ref contract, player_id, account);
            self.skins.write((player_id, theme), owned | flag);
            contract
                .emit(
                    SkinBought { player_id, theme, plan, cobbles: price, balance: account.cobbles },
                );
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
            let mut contract = self.get_contract_mut();
            contract.emit(SkinsActivated { player_id, active });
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

        /// Reserves the skin of `plan` in `theme` to the players whose tier of that plan is at
        /// least `min_tier`, owner only; 0 reserves nothing. Emits `SkinTierSet`.
        #[inline(always)]
        fn set_skin_tier(
            ref self: ComponentState<TContractState>, theme: u8, plan: u8, min_tier: u8,
        ) {
            // [Check] The owner, a theme, a plan
            let mut contract = self.get_contract_mut();
            Access::assert_owner(@contract);
            assert(theme != 0 && plan != 0 && plan <= PLANS, errors::INVALID_SKIN);
            // [Effect] The tier
            self.skin_tiers.write((theme, plan), min_tier);
            contract.emit(SkinTierSet { theme, plan, min_tier });
        }

        #[inline(always)]
        fn skin_tier(self: @ComponentState<TContractState>, theme: u8, plan: u8) -> u8 {
            self.skin_tiers.read((theme, plan))
        }
    }
}

/// The hosting of `SkinComponent` without `component!` (#1181, A3; `paved::ports::host`): its
/// `HasComponent` from the `Host` port, so its empty `Event` stays out of the host's event enum and
/// ABI. A host embeds it with `impl SkinHosted = host::Hosted<ContractState>;`.
pub mod host {
    use paved::ports::host::HostPort;
    use super::SkinComponent::{ComponentState, Event, HasComponent, unsafe_new_component_state};

    pub impl Hosted<
        TContractState, impl Host: HostPort<TContractState>, +Drop<TContractState>,
    > of HasComponent<TContractState> {
        #[inline(always)]
        fn get_component(self: @TContractState) -> @ComponentState<TContractState> {
            @unsafe_new_component_state::<TContractState>()
        }

        #[inline(always)]
        fn get_component_mut(ref self: TContractState) -> ComponentState<TContractState> {
            unsafe_new_component_state::<TContractState>()
        }

        #[inline(always)]
        fn get_contract(self: @ComponentState<TContractState>) -> @TContractState {
            @Host::contract()
        }

        #[inline(always)]
        fn get_contract_mut(ref self: ComponentState<TContractState>) -> TContractState {
            Host::contract()
        }

        /// The component emits nothing of its own: its events are the host's.
        fn emit<S, impl IntoImp: Into<S, Event>>(
            ref self: ComponentState<TContractState>, event: S,
        ) {
            let _event: Event = IntoImp::into(event);
        }
    }
}
