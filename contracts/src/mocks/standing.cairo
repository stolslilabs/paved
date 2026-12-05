// TEST ONLY: never deploy this contract.

//! A stand-in for `Matchmaker`'s `league` view (#1194), the remote side of the `Standing` port:
//! the Tournament's tests set each player's league, the Guild's their crowns. `tests::tournament`
//! also reads a league from the real `Matchmaker`.

use starknet::ContractAddress;

#[starknet::interface]
pub trait IStandingMock<TContractState> {
    fn set_league(ref self: TContractState, village: ContractAddress, league: u8);
    /// The crowns `league` answers for `village` (#1195: a guild's requirement).
    fn set_crowns(ref self: TContractState, village: ContractAddress, crowns: u32);
}

#[starknet::contract]
pub mod StandingMock {
    use paved::systems::matchmaker::LeagueStatus;
    use starknet::ContractAddress;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use super::IStandingMock;

    #[storage]
    struct Storage {
        leagues: Map<ContractAddress, u8>,
        crowns: Map<ContractAddress, u32>,
    }

    /// `IMatchmaker::league`'s selector and answer: the league and the crowns set, every other
    /// field 0.
    #[external(v0)]
    fn league(self: @ContractState, village: ContractAddress) -> LeagueStatus {
        LeagueStatus {
            season: 0,
            crowns: self.crowns.read(village),
            league: self.leagues.read(village),
            peak: 0,
            attacks: 0,
            pending: 0,
        }
    }

    #[abi(embed_v0)]
    impl StandingMockImpl of IStandingMock<ContractState> {
        fn set_league(ref self: ContractState, village: ContractAddress, league: u8) {
            self.leagues.write(village, league);
        }

        fn set_crowns(ref self: ContractState, village: ContractAddress, crowns: u32) {
            self.crowns.write(village, crowns);
        }
    }
}
