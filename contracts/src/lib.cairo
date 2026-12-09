pub mod constants;
pub mod day;
pub mod engine;
pub mod events;
pub mod quests;
pub mod seed;
pub mod store;
pub mod views;
pub mod vrf;

pub mod types {
    pub mod area;
    pub mod category;
    pub mod deck;
    pub mod direction;
    pub mod layout;
    pub mod mode;
    pub mod move;
    pub mod orientation;
    pub mod plan;
    pub mod spot;
}

pub mod elements {
    pub mod decks {
        pub mod base;
        pub mod interface;
        pub mod simple;
    }

    pub mod layouts {
        pub mod ccccccccc;
        pub mod cccccfffc;
        pub mod cccccfrfc;
        pub mod cfffcfffc;
        pub mod ffcfffcff;
        pub mod ffcfffffc;
        pub mod ffffcccff;
        pub mod ffffffcff;
        pub mod interface;
        pub mod rfffrfcfr;
        pub mod rfffrfffr;
        pub mod rfrfcccfr;
        pub mod rfrfffcfr;
        pub mod rfrfffffr;
        pub mod rfrfrfcff;
        pub mod sfrfrfcfr;
        pub mod sfrfrfffr;
        pub mod sfrfrfrfr;
        pub mod wffffffff;
        pub mod wfffffffr;
    }
}

pub mod economy {
    pub mod curve;
    pub mod ekubo;
    pub mod mean;
}

pub mod avatar {
    pub mod catalogue;
    pub mod item;
    pub mod look;
    pub mod name;
}

pub mod helpers {
    pub mod bitmap;
    pub mod math;
    pub mod multiplier;
    pub mod packing;
    pub mod random_deck;
}

pub mod matchmaker {
    pub mod crowns;
    pub mod leagues;
}

pub mod attack {
    pub mod errors;
    pub mod packing;
    pub mod rules;
}

pub mod schedule {
    pub mod clock;
    pub mod packing;
}

pub mod models {
    pub mod builder;
    pub mod game;
    pub mod index;
    pub mod tile;
}

pub mod purse {
    pub mod errors;
    pub mod packing;
}

pub mod level {
    pub mod curve;
}

pub mod chests {
    pub mod errors;
    pub mod packing;
    pub mod rules;
}

pub mod estate {
    pub mod errors;
    pub mod inventory;
    pub mod rules;
    pub mod starters;
}

pub mod village {
    pub mod errors;
    pub mod packing;
    pub mod rules;
}

pub mod shop {
    pub mod errors;
    pub mod rules;
}

pub mod trial {
    pub mod context;
    pub mod puzzle;
}

pub mod ration {
    pub mod rules;
}

pub mod colossus {
    pub mod draw;
    pub mod grid;
    pub mod packing;
    pub mod rules;
    pub mod stones;
    pub mod tables;
}

pub mod masterpiece {
    pub mod crowns;
    pub mod histogram;
    pub mod packing;
    pub mod rules;
}

pub mod expedition {
    pub mod maps;
    pub mod packing;
    pub mod rules;
}

pub mod tournament {
    pub mod packing;
    pub mod rules;
}

pub mod guild {
    pub mod messages;
    pub mod packing;
    pub mod rules;
}

pub mod joust {
    pub mod packing;
    pub mod rules;
}

pub mod missions {
    pub mod milestones;
    pub mod packing;
    pub mod rules;
    pub mod tutorial;
}

pub mod packs {
    pub mod packing;
}

pub mod skins {
    pub mod packing;
}

pub mod ports {
    pub mod access;
    pub mod draw;
    pub mod economy;
    pub mod engine;
    pub mod estate;
    pub mod facts;
    pub mod herald;
    pub mod ledger;
    pub mod matchup;
    pub mod milestones;
    pub mod mint;
    pub mod missions;
    pub mod organiser;
    pub mod purchase;
    pub mod purse;
    pub mod replay;
    pub mod roster;
    pub mod snapshot;
    pub mod spoils;
    pub mod standing;
    pub mod stock;
    pub mod tutorial;
}

pub mod components {
    pub mod attacks;
    pub mod bucketable;
    pub mod campaigns;
    pub mod challenge;
    pub mod chest;
    pub mod colossus;
    pub mod crownable;
    pub mod deckable;
    pub mod drawable;
    pub mod engine_host;
    pub mod expedition;
    pub mod guild;
    pub mod hall;
    pub mod hostable;
    pub mod joust;
    pub mod layout;
    pub mod leagueable;
    pub mod level;
    pub mod masterpiece;
    pub mod milestone;
    pub mod missions;
    pub mod ownable;
    pub mod pack;
    pub mod payable;
    pub mod playable;
    pub mod purse;
    pub mod puzzle;
    pub mod ration;
    pub mod schedulable;
    pub mod seasonable;
    pub mod seeded;
    pub mod shieldable;
    pub mod shop;
    pub mod signed;
    pub mod skin;
    pub mod stock;
    pub mod tournament;
    pub mod tutorial;
}

pub mod systems {
    pub mod account;
    pub mod arena;
    pub mod avatar;
    pub mod challenge;
    pub mod collection;
    pub mod colossus;
    pub mod economy;
    pub mod engine;
    pub mod faucet;
    pub mod guild;
    pub mod masterpiece;
    pub mod matchmaker;
    pub mod missions;
    pub mod story;
    pub mod token;
    pub mod tournament;
    pub mod trial;
    pub mod vault;
    pub mod village;
    pub mod voyage;
}

pub mod structure {
    pub mod assessment;
    pub mod forest;
    pub mod oriented;
    pub mod owners;
    pub mod placement;
    pub mod record;
    pub mod state;
    pub mod tables;
    pub mod walk;
}

pub mod mocks {
    pub mod account;
    pub mod campaigns_host;
    pub mod challenge_host;
    pub mod drawer;
    pub mod engine_host;
    pub mod facts;
    pub mod fixed_vrf;
    pub mod layout_host;
    pub mod level;
    pub mod organiser;
    pub mod purse;
    pub mod reentrant_signer;
    pub mod reentrant_token;
    pub mod router;
    pub mod schedule_host;
    pub mod signer;
    pub mod standing;
    pub mod stock_host;
    pub mod token;
    pub mod vrf;
    pub mod erc20 {
        pub mod erc20;
        pub mod interface;
    }
}

#[cfg(test)]
pub mod tests {
    pub mod arena;
    pub mod assembly;
    pub mod avatar;
    pub mod campaigns_component;
    pub mod challenge_component;
    pub mod challenge_vrf;
    pub mod chests;
    pub mod collection;
    pub mod colossus;
    pub mod deck_walk;
    pub mod differential;
    pub mod differential_g7a;
    pub mod draw_mask;
    pub mod e2e;
    pub mod economy;
    pub mod engine;
    pub mod estate;
    pub mod golden;
    pub mod guild;
    pub mod joust;
    pub mod leagues;
    pub mod ledger;
    pub mod legacy;
    pub mod legacy_d18;
    pub mod legacy_g1;
    pub mod legacy_g5;
    pub mod legacy_g7a;
    pub mod masterpiece;
    pub mod matchmaker;
    pub mod matchmaker_system;
    pub mod milestones;
    pub mod oracle;
    pub mod owners;
    pub mod properties;
    pub mod schedulable;
    pub mod seed;
    pub mod setup;
    pub mod shop;
    pub mod story;
    pub mod tournament;
    pub mod trial;
    pub mod village;
    pub mod voyage;
    pub mod vrf;
    pub mod walk_cost;
    pub mod xp_level;
}
