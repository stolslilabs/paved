// Starknet imports

use starknet::ContractAddress;

// Interfaces

/// What `Challenge`'s purchase calls on the entry token. Since D-20 nothing here transfers out of
/// the game contract: the prize's `refund` (and `pay`) left with it.

#[starknet::interface]
pub trait IERC20<TContractState> {
    fn transferFrom(
        ref self: TContractState, sender: ContractAddress, recipient: ContractAddress, amount: u256,
    ) -> bool;
}

// Component

#[starknet::component]
pub mod PayableComponent {
    // Starknet imports

    use core::num::traits::Zero;
    use paved::systems::economy::{DAY, IEconomyDispatcher, IEconomyDispatcherTrait};
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address, get_contract_address};
    use super::{IERC20Dispatcher, IERC20DispatcherTrait};

    pub const PAY_FAILED: felt252 = 'ERC20: pay failed';

    // Storage

    #[storage]
    pub struct Storage {
        pub token_address: ContractAddress,
    }

    // Events

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {}

    #[generate_trait]
    pub impl InternalImpl<
        TContractState, +HasComponent<TContractState>,
    > of InternalTrait<TContractState> {
        fn initialize(ref self: ComponentState<TContractState>, token_address: ContractAddress) {
            // [Storage] Set token address
            self.token_address.write(token_address);
        }

        /// The purchase of a Challenge game (economy.md section 1, P-31; from `Challenge`, #1211):
        /// `stake x unit` of the token go from the player straight to `Economy`, then
        /// `Economy.purchase` splits them, in the same call, for this game's own id. `Economy`
        /// checks the stake (1 to 10) and the price. A referrer counts only if it is a non-zero
        /// address other than the payer (D-25: no registration) and other than the two protocol
        /// addresses the host knows, `Economy` and the host itself; any of those is ignored (no
        /// referral). Paid to `Economy`, the referral would be swept back into the margin and
        /// `Purchased` would count it twice; paid to the host, it would be stranded (nothing here
        /// transfers the token out).
        fn purchase(
            self: @ComponentState<TContractState>,
            economy: ContractAddress,
            game_id: u32,
            unit: u256,
            stake: u8,
            referrer: ContractAddress,
            min_out: u256,
        ) {
            let player = get_caller_address();
            let economy = IEconomyDispatcher { contract_address: economy };
            let referred = referrer.is_non_zero()
                && referrer != player
                && referrer != economy.contract_address
                && referrer != get_contract_address();
            let referrer = if referred {
                referrer
            } else {
                Zero::zero()
            };
            let price = stake.into() * unit;
            let token = IERC20Dispatcher { contract_address: self.token_address.read() };
            assert(token.transferFrom(player, economy.contract_address, price), PAY_FAILED);
            economy
                .purchase(
                    game_id, player, get_block_timestamp() / DAY, stake, price, referrer, min_out,
                );
        }
    }
}
