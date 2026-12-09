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
        /// The league in the low byte, the crowns above: one read per `league`, as before the
        /// crowns (#1195), so the Tournament's gas figures do not move.
        standings: Map<ContractAddress, u64>,
    }

    /// `IMatchmaker::league`'s selector and answer: the league and the crowns set, every other
    /// field 0.
    #[external(v0)]
    fn league(self: @ContractState, village: ContractAddress) -> LeagueStatus {
        let standing = self.standings.read(village);
        LeagueStatus {
            season: 0,
            crowns: (standing / 0x100).try_into().unwrap(),
            league: (standing % 0x100).try_into().unwrap(),
            peak: 0,
            attacks: 0,
            pending: 0,
        }
    }

    #[abi(embed_v0)]
    impl StandingMockImpl of IStandingMock<ContractState> {
        fn set_league(ref self: ContractState, village: ContractAddress, league: u8) {
            let standing = self.standings.read(village);
            self.standings.write(village, standing - standing % 0x100 + league.into());
        }

        fn set_crowns(ref self: ContractState, village: ContractAddress, crowns: u32) {
            let standing = self.standings.read(village);
            self.standings.write(village, standing % 0x100 + crowns.into() * 0x100);
        }
    }
}
