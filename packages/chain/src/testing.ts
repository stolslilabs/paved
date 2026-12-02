// Test doubles for the indexer API. A separate entry (`@paved/chain/testing`) so that no app code
// can reach the fixture server through the package's public entry.
export { FIXTURE_ADA, FIXTURE_BO, FIXTURE_HEAD, FIXTURE_CY, FIXTURE_TOURNAMENT, FixtureIndexer, RUNNING_GAME } from "./indexer-fixture";
export type { FixtureState } from "./indexer-fixture";
// The economy's doubles (P8): in-memory views and a pool quoter.
export { FAKE_CHAIN_ID, FAKE_ROUTER, FAKE_ROUTER_FILE, FAKE_UNIT, FakeEconomy, FakePoolQuoter, fakeTerms } from "./economy/fake";
// The Cobbles claims of `Missions` in memory (cobbles v1), on a `FakeGameViews` ledger.
export { FakeClaimer } from "./cobbles-fake";
