#!/usr/bin/env python3
"""The wiring of the Contracts v2 set as data (#1200, D1): contracts/deployments/set/wiring.json and schedules.json.

Usage (python3 -I scripts/wiring.py <command>):
  check                    static, no build: every row names a setter and a view of the committed ABIs with the right
                           number of arguments; every address setter of an ABI (a `set_*` that takes a ContractAddress)
                           is in a row or in `elsewhere`; every ABI is a contract of the table or in `elsewhere`; every
                           holder of a schedule has `set_schedule` and every ABI with `set_schedule` holds a kind; the
                           generated Cairo table (contracts/src/tests/assembly/wiring.cairo) is up to date (that part
                           needs scarb, for `scarb fmt`; skipped and said without it). Exit 1 with each problem on
                           stderr.
  cairo                    rewrites contracts/src/tests/assembly/wiring.cairo from the JSON, through `scarb fmt` (so
                           `scarb fmt --check` passes on it).
  rows <mode> NAME=ADDR... the rows a deployment of <mode> (`economy`: the whole set, `no-economy`: without the economy's
                           contracts and rows) sets, resolved against the addresses given (`VrfProvider=` included), one
                           per line, tab-separated: label, the view's call (address, view, arguments), the index of the
                           first felt compared, the expected felts, the setter's call (address, setter, arguments).
  schedules NAME=ADDR...   the schedules to set, one line per holder present: address, kind, then the schedule's
                           fields after origin and since (period, window_days, the four phase days, every,
                           phase_of_cycle).
  names <mode>             the contracts a deployment of <mode> holds, in deploy order.
  quests                   the PvP quests of quests.json, one per line: id task total start duration interval, then
                           the storage slots of its definition on Missions (quiver's `Quest_definitions` and
                           `Quest_tasks`, as deploy.sh's FRESH_QUEST_SLOTS and FRESH_QUEST_TASK_SLOTS).
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WIRING = os.path.join(ROOT, "contracts", "deployments", "set", "wiring.json")
SCHEDULES = os.path.join(ROOT, "contracts", "deployments", "set", "schedules.json")
QUESTS = os.path.join(ROOT, "contracts", "deployments", "set", "quests.json")
PVP_TASKS = (19, 20, 21, 22)  # constants.cairo: TASK_PVP_ATTACK, _STARS, _WIN, _THREE_STARS
DAY, WEEK, FIRST_MONDAY = 86400, 604800, 345600
ABIS = os.path.join(ROOT, "contracts", "abis")
CAIRO = os.path.join(ROOT, "contracts", "src", "tests", "assembly", "wiring.cairo")
VRF = "VrfProvider"
GROUPS = {"core": 0, "economy": 1, "no-economy": 2}


def load():
    with open(WIRING) as f:
        wiring = json.load(f)
    with open(SCHEDULES) as f:
        schedules = json.load(f)
    return wiring, schedules


def functions(name):
    """The functions of an ABI by name: (inputs, outputs, mutability)."""
    with open(os.path.join(ABIS, name + ".json")) as f:
        abi = json.load(f)
    out = {}

    def walk(items):
        for item in items:
            if item.get("type") == "interface":
                walk(item["items"])
            elif item.get("type") == "function":
                out[item["name"]] = (item["inputs"], item.get("outputs", []), item.get("state_mutability"))

    walk(abi)
    return out


def expected(row):
    return row["expect_all"] if "expect_all" in row else [row["expect"]]


def in_mode(group, mode):
    return group == "core" or group == mode


# Starknet's Pedersen hash (the STARK curve, y^2 = x^3 + x + b over P, and its five constant points), for the storage
# slots of a quest's definition: pedersen(sn_keccak(name), id) reduced below 2^251 - 256, as starknet.js computes them.
P = 0x800000000000011000000000000000000000000000000000000000000000001
PEDERSEN = [
    (2089986280348253421170679821480865132823066470938446095505822317253594081284,
     1713931329540660377023406109199410414810705867260802078187082345529207694986),
    (996781205833008774514500082376783249102396023663454813447423147977397232763,
     1668503676786377725805489344771023921079126552019160156920634619255970485781),
    (2251563274489750535117886426533222435294046428347329203627021249169616184184,
     1798716007562728905295480679789526322175868328062420237419143593021674992973),
    (2138414695194151160943305727036575959195309218611738193261179310511854807447,
     113410276730064486255102093846540133784865286929052426931474106396135072156),
    (2379962749567351885752724891227938183011949129833673362440656643086021394946,
     776496453633298175483985398648758586525933812536653089401905292063708816422),
]
# sn_keccak of quiver 0.2.0's two maps (keccak-256, the low 250 bits); `check` proves them on deploy.sh's slot tables.
QUEST_DEFINITIONS = 0xac858cde1697452f2bfc059b6223567cd8da83f1c70029f6d5827131dbbc4c
QUEST_TASKS = 0x18c088638429dcc661dfc969c9e90f383963fa3ae81e3855e8ae0fc3059afd6


def ec_add(a, b):
    if a is None:
        return b
    if b is None:
        return a
    if a[0] == b[0]:
        if (a[1] + b[1]) % P == 0:
            return None
        m = (3 * a[0] * a[0] + 1) * pow(2 * a[1], -1, P) % P
    else:
        m = (b[1] - a[1]) * pow(b[0] - a[0], -1, P) % P
    x = (m * m - a[0] - b[0]) % P
    return x, (m * (a[0] - x) - a[1]) % P


def pedersen(x, y):
    point = PEDERSEN[0]
    for value, low, high in ((x, PEDERSEN[1], PEDERSEN[2]), (y, PEDERSEN[3], PEDERSEN[4])):
        for bits, base in ((value & ((1 << 248) - 1), low), (value >> 248, high)):
            while bits:
                if bits & 1:
                    point = ec_add(point, base)
                base = ec_add(base, base)
                bits >>= 1
    return point[0]


def slot(base, key):
    return hex(pedersen(base, key) % (2**251 - 256))


def load_quests():
    with open(QUESTS) as f:
        return json.load(f)["quests"]


def quest_errors():
    """The quests Missions.list_quest would refuse, or that the deployment's catalogue (ids 1 to 16) holds."""
    errors, seen = [], set()
    for q in load_quests():
        label = f"quests.json: quest {q['id']} ({q['name']})"
        if q["id"] in seen:
            errors.append(f"{label}: id given twice")
        seen.add(q["id"])
        if not 17 <= q["id"] <= 63:
            errors.append(f"{label}: id outside 17 to 63 (1 to 16 are deploy.sh's FRESH_QUESTS, 63 is MAX_COBBLE_ID)")
        if q["task"] not in PVP_TASKS:
            errors.append(f"{label}: task {q['task']} is not a PvP task (19 to 22)")
        if not 1 <= q["total"] <= 65535:
            errors.append(f"{label}: total {q['total']} outside 1 to 65535 (MAX_QUEST_TOTAL)")
        daily = (q["duration"], q["interval"]) == (DAY, DAY) and q["start"] % DAY == 0
        weekly = (q["duration"], q["interval"]) == (WEEK, WEEK) and (q["start"] - FIRST_MONDAY) % WEEK == 0
        if not (daily or weekly):
            errors.append(f"{label}: neither a daily nor a weekly schedule")
    return errors


def quest_lines():
    for q in load_quests():
        fields = [str(q[k]) for k in ("id", "task", "total", "start", "duration", "interval")]
        print(" ".join(fields + [slot(QUEST_DEFINITIONS, q["id"]), slot(QUEST_TASKS, q["id"])]))


def slot_errors():
    """The slots this file computes against deploy.sh's tables of FRESH_QUESTS (the same maps, other ids)."""
    import re
    with open(os.path.join(ROOT, "scripts", "deploy.sh")) as f:
        src = f.read()

    def table(name):
        return re.findall(r"0x[0-9a-f]+", re.search(name + r"=\((.*?)\n\)", src, re.S).group(1))

    ids = [int(m) for m in re.findall(r'"(\d+) \d+ \d+ \d+ \d+ \d+"', re.search(r"FRESH_QUESTS=\((.*?)\n\)", src, re.S).group(1))]
    errors = []
    for name, base in (("FRESH_QUEST_SLOTS", QUEST_DEFINITIONS), ("FRESH_QUEST_TASK_SLOTS", QUEST_TASKS)):
        for qid, want in zip(ids, table(name)):
            if int(slot(base, qid), 16) != int(want, 16):
                errors.append(f"scripts/deploy.sh {name}: quest {qid}'s slot is {want}, wiring.py computes {slot(base, qid)}")
    return errors


def check():
    wiring, schedules = load()
    errors = quest_errors() + slot_errors()
    names = [c["name"] for c in wiring["contracts"]]
    elsewhere = wiring.get("elsewhere", {})
    abi_names = sorted(f[:-5] for f in os.listdir(ABIS) if f.endswith(".json"))
    for name in abi_names:
        if name not in names and name not in elsewhere:
            errors.append(f"contracts/abis/{name}.json: a contract of no row of `contracts` and not in `elsewhere`")
    for c in wiring["contracts"]:
        if c["name"] not in abi_names:
            errors.append(f"contract {c['name']}: no ABI in contracts/abis")
        if c["group"] not in ("core", "economy"):
            errors.append(f"contract {c['name']}: group {c['group']} is neither core nor economy")
    covered = set()
    groups = {c["name"]: c["group"] for c in wiring["contracts"]}
    for i, row in enumerate(wiring["wiring"]):
        label = f"row {i + 1} ({row['contract']}.{row['set']})"
        if row["contract"] not in names:
            errors.append(f"{label}: {row['contract']} is not a contract of the table")
            continue
        if row.get("group") not in GROUPS:
            errors.append(f"{label}: group {row.get('group')} unknown")
        fns = functions(row["contract"])
        covered.add(f"{row['contract']}.{row['set']}")
        for key, args_key in (("set", "args"), ("get", "get_args")):
            fn = fns.get(row[key])
            args = row.get(args_key, [])
            if fn is None:
                errors.append(f"{label}: {row['contract']} has no function {row[key]}")
            elif len(fn[0]) != len(args):
                errors.append(f"{label}: {row[key]} takes {len(fn[0])} arguments, the row gives {len(args)}")
            elif key == "get" and fn[2] != "view":
                errors.append(f"{label}: {row[key]} is not a view")
        for token in row.get("args", []) + row.get("get_args", []) + expected(row):
            if isinstance(token, str) and token != VRF:
                if token not in names:
                    errors.append(f"{label}: {token} is not a contract of the table")
                elif groups[token] == "economy" and row.get("group") != "economy":
                    errors.append(f"{label}: names {token}, an economy contract, in a row of group {row.get('group')}")
        if groups[row["contract"]] == "economy" and row.get("group") != "economy":
            errors.append(f"{label}: a row of an economy contract must be of group economy")
    for name in names:
        if name not in abi_names:
            continue
        for fname, (inputs, _, mut) in functions(name).items():
            takes_address = any(i["type"].endswith("ContractAddress") for i in inputs)
            if fname.startswith("set_") and takes_address and mut == "external":
                key = f"{name}.{fname}"
                if key not in covered and key not in elsewhere:
                    errors.append(f"{key}: an address setter in no row of contracts/deployments/set/wiring.json and not in `elsewhere`")
    holders = set()
    for k in schedules["kinds"]:
        s = k["schedule"]
        if len(s["phase_days"]) != 4:
            errors.append(f"schedule {k['name']}: phase_days holds {len(s['phase_days'])} days, not 4")
        for holder in k["holders"]:
            holders.add(holder)
            if holder not in names or "set_schedule" not in functions(holder):
                errors.append(f"schedule {k['name']}: holder {holder} has no set_schedule")
    for name in names:
        if name in abi_names and "set_schedule" in functions(name) and name not in holders:
            errors.append(f"{name}: has set_schedule but holds no kind of contracts/deployments/set/schedules.json")
    table = formatted()
    try:
        with open(CAIRO) as f:
            if table is not None and f.read() != table:
                errors.append("contracts/src/tests/assembly/wiring.cairo is stale: run python3 -I scripts/wiring.py cairo")
    except FileNotFoundError:
        errors.append("contracts/src/tests/assembly/wiring.cairo is missing: run python3 -I scripts/wiring.py cairo")
    for e in errors:
        print(f"wiring.py: {e}", file=sys.stderr)
    if errors:
        return 1
    print(f"wiring.py: {len(wiring['wiring'])} rows, {len(names)} contracts, {len(schedules['kinds'])} schedules: every "
          "address setter of the ABIs is wired or listed, " + (
              "the Cairo table is up to date" if table is not None else "the Cairo table not compared (scarb absent)"))
    return 0


def felt(token, addresses):
    if isinstance(token, bool):
        return "0x1" if token else "0x0"
    if isinstance(token, int):
        return hex(token)
    if token not in addresses:
        raise SystemExit(f"wiring.py: no address given for {token}")
    return addresses[token]


def parse_addresses(args):
    out = {}
    for a in args:
        name, _, address = a.partition("=")
        if address:
            out[name] = address
    return out


def rows(mode, args):
    if mode not in ("economy", "no-economy"):
        raise SystemExit("wiring.py rows: mode is economy or no-economy")
    wiring, _ = load()
    addresses = parse_addresses(args)
    for row in wiring["wiring"]:
        if not in_mode(row["group"], mode):
            continue
        target = felt(row["contract"], addresses)
        get = " ".join([target, row["get"]] + [felt(t, addresses) for t in row.get("get_args", [])])
        expect = " ".join(felt(t, addresses) for t in expected(row))
        sets = " ".join([target, row["set"]] + [felt(t, addresses) for t in row["args"]])
        label = f"{row['contract']}.{row['set']}({', '.join(str(t) for t in row['args'])})"
        print("\t".join([label, get, str(row.get("at", 0)), expect, sets]))


def schedule_lines(args):
    _, schedules = load()
    addresses = parse_addresses(args)
    for k in schedules["kinds"]:
        s = k["schedule"]
        fields = [s["period"], s["window_days"], *s["phase_days"], s["every"], s["phase_of_cycle"]]
        for holder in k["holders"]:
            if holder in addresses:
                print(" ".join([addresses[holder], str(k["kind"])] + [str(x) for x in fields]))


def names(mode):
    wiring, _ = load()
    for c in wiring["contracts"]:
        if in_mode(c["group"], mode):
            print(c["name"])


def formatted():
    """cairo() through `scarb fmt`, in a package of its own (the contracts' edition): None without scarb."""
    scarb = shutil.which("scarb")
    if scarb is None:
        return None
    with tempfile.TemporaryDirectory() as tmp:
        os.makedirs(os.path.join(tmp, "src"))
        with open(os.path.join(tmp, "Scarb.toml"), "w") as f:
            f.write('[package]\nname = "wiring_fmt"\nversion = "0.1.0"\nedition = "2023_11"\n')
        with open(os.path.join(tmp, "src", "lib.cairo"), "w") as f:
            f.write(cairo())
        # Exit 1 means the formatter changed the file; its output is the formatted file either way.
        run = subprocess.run([scarb, "fmt", "--emit", "stdout", "src/lib.cairo"], cwd=tmp, capture_output=True,
                             text=True)
        if run.returncode not in (0, 1) or not run.stdout.startswith("//!"):
            raise SystemExit(f"wiring.py: scarb fmt failed: {run.stderr.strip()}")
        return run.stdout


def const(name):
    out = ""
    for i, ch in enumerate(name):
        if ch.isupper() and i:
            out += "_"
        out += ch.upper()
    return out


def cairo():
    wiring, schedules = load()
    names_ = [c["name"] for c in wiring["contracts"]]
    index = {n: i for i, n in enumerate(names_)}
    index[VRF] = len(names_)

    def arg(token):
        if isinstance(token, bool):
            return f"Arg::Value({1 if token else 0})"
        if isinstance(token, int):
            return f"Arg::Value({token})"
        return f"Arg::Contract({const(token)})"

    def span(tokens):
        return "array![" + ", ".join(arg(t) for t in tokens) + "].span()"

    lines = [
        "//! The wiring of the Contracts v2 set (#1200, D1), generated by `scripts/wiring.py cairo` from",
        "//! `contracts/deployments/set/wiring.json`, `schedules.json` and `quests.json`: do not edit, change the JSON and regenerate",
        "//! (`scripts/wiring.py check` fails on a stale copy).",
        "",
        "/// A row's argument: a contract of the table (its index below) or a literal felt.",
        "#[derive(Copy, Drop, Debug, PartialEq)]",
        "pub enum Arg {",
        "    Contract: u8,",
        "    Value: felt252,",
        "}",
        "",
        "/// One address or allow-list: the setter its owner calls on `contract`, and the view that reads it",
        "/// back (`expect`, compared from the felt `at` of the view's answer).",
        "#[derive(Copy, Drop, Debug)]",
        "pub struct Row {",
        "    pub contract: u8,",
        "    pub set: felt252,",
        "    pub args: Span<Arg>,",
        "    pub get: felt252,",
        "    pub get_args: Span<Arg>,",
        "    pub at: u32,",
        "    pub expect: Span<Arg>,",
        "    pub group: u8,",
        "}",
        "",
        "/// One schedule to set on a holder: `set_schedule(kind, origin, since, fields...)`, the origin and",
        "/// `since` derived from the holder's clock.",
        "#[derive(Copy, Drop, Debug)]",
        "pub struct ScheduleRow {",
        "    pub holder: u8,",
        "    pub kind: u8,",
        "    pub fields: Span<felt252>,",
        "}",
        "",
        "/// A PvP quest of `quests.json`, defined and listed by Missions' owner.",
        "#[derive(Copy, Drop, Debug)]",
        "pub struct QuestRow {",
        "    pub id: u32,",
        "    pub task: u32,",
        "    pub total: u32,",
        "    pub start: u64,",
        "    pub duration: u32,",
        "    pub interval: u32,",
        "}",
        "",
        "pub const GROUP_CORE: u8 = 0;",
        "pub const GROUP_ECONOMY: u8 = 1;",
        "pub const GROUP_NO_ECONOMY: u8 = 2;",
        "",
        "/// The contracts, in deploy order, then the VRF provider.",
    ]
    for n in names_:
        lines.append(f"pub const {const(n)}: u8 = {index[n]};")
    lines.append(f"pub const {const(VRF)}: u8 = {index[VRF]};")
    lines.append(f"pub const CONTRACT_COUNT: u8 = {len(names_)};")
    lines += ["", "/// Whether each contract belongs to the economy (left out of a deployment without it).",
              "pub fn economy_contracts() -> Span<bool> {"]
    lines.append("    array![" + ", ".join("true" if c["group"] == "economy" else "false" for c in wiring["contracts"]) + "].span()")
    lines += ["}", "", "pub fn rows() -> Array<Row> {", "    array!["]
    for row in wiring["wiring"]:
        lines += [
            "        Row {",
            f"            contract: {const(row['contract'])},",
            f"            set: selector!(\"{row['set']}\"),",
            f"            args: {span(row['args'])},",
            f"            get: selector!(\"{row['get']}\"),",
            f"            get_args: {span(row.get('get_args', []))},",
            f"            at: {row.get('at', 0)},",
            f"            expect: {span(expected(row))},",
            f"            group: GROUP_{const(row['group'].replace('-', '_').title().replace('_', ''))},",
            "        },",
        ]
    lines += ["    ]", "}", "", "pub fn schedules() -> Array<ScheduleRow> {", "    array!["]
    for k in schedules["kinds"]:
        s = k["schedule"]
        fields = [s["period"], s["window_days"], *s["phase_days"], s["every"], s["phase_of_cycle"]]
        for holder in k["holders"]:
            lines.append(
                f"        ScheduleRow {{ holder: {const(holder)}, kind: {k['kind']}, fields: array!["
                + ", ".join(str(x) for x in fields) + "].span() },"
            )
    lines += ["    ]", "}", "", "pub fn quests() -> Array<QuestRow> {", "    array!["]
    for q in load_quests():
        lines.append(
            f"        QuestRow {{ id: {q['id']}, task: {q['task']}, total: {q['total']}, start: {q['start']}, "
            f"duration: {q['duration']}, interval: {q['interval']} }},"
        )
    lines += ["    ]", "}", ""]
    return "\n".join(lines)


def main():
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "check":
        return check()
    if cmd == "cairo":
        os.makedirs(os.path.dirname(CAIRO), exist_ok=True)
        table = formatted()
        if table is None:
            raise SystemExit("wiring.py cairo: needs scarb (scarb fmt)")
        with open(CAIRO, "w") as f:
            f.write(table)
        return 0
    if cmd == "rows":
        rows(args[0] if args else "", args[1:])
        return 0
    if cmd == "schedules":
        schedule_lines(args)
        return 0
    if cmd == "quests":
        quest_lines()
        return 0
    if cmd == "names":
        names(args[0] if args else "economy")
        return 0
    raise SystemExit(__doc__)


if __name__ == "__main__":
    sys.exit(main())
