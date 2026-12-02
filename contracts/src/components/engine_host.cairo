//! The host of the engine (#1180, A2): a contract that plays keeps the class hash of `Engine` and
//! reaches it by library call (`paved::engine`).
//!
//! The engine's code then runs on the host's storage, as the host: a class hash is trusted with
//! everything the host holds (`docs/architecture/class-headroom.md`, "Security"). So the hash is
//! the owner's only: the host gates `set_class` behind its owner and calls it from its constructor,
//! and `set_class` refuses zero and any class whose `version` is not `ENGINE_VERSION` (a hash of
//! another class, or of no declared class, reverts). Storage, flat: `engine_class` (a new name
//! only, `docs/architecture/upgrades.md`).

#[starknet::component]
pub mod EngineHostComponent {
    use core::num::traits::Zero;
    use paved::engine::{ENGINE_VERSION, IEngineDispatcherTrait, IEngineLibraryDispatcher};
    use starknet::ClassHash;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};

    pub mod errors {
        pub const ZERO_CLASS: felt252 = 'Engine: class is zero';
        pub const WRONG_CLASS: felt252 = 'Engine: wrong class';
        pub const NO_CLASS: felt252 = 'Engine: class not set';
    }

    #[storage]
    pub struct Storage {
        pub engine_class: ClassHash,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        EngineClassSet: EngineClassSet,
    }

    /// Emitted when the host's owner sets the class of the engine.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct EngineClassSet {
        pub class_hash: ClassHash,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState, +HasComponent<TContractState>,
    > of InternalTrait<TContractState> {
        /// Sets the class of the engine: the caller has checked the owner. Never zero, and its
        /// `version` must be `ENGINE_VERSION` (one library call, here only). Emits
        /// `EngineClassSet`.
        fn set_class(ref self: ComponentState<TContractState>, class_hash: ClassHash) {
            assert(class_hash.is_non_zero(), errors::ZERO_CLASS);
            let version = IEngineLibraryDispatcher { class_hash }.version();
            assert(version == ENGINE_VERSION, errors::WRONG_CLASS);
            self.engine_class.write(class_hash);
            self.emit(EngineClassSet { class_hash });
        }

        /// The engine, its class hash read once (one read per transaction: keep the dispatcher).
        fn engine(self: @ComponentState<TContractState>) -> IEngineLibraryDispatcher {
            let class_hash = self.engine_class.read();
            assert(class_hash.is_non_zero(), errors::NO_CLASS);
            IEngineLibraryDispatcher { class_hash }
        }
    }
}
