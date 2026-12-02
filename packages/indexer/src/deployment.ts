// Reads `contracts/deployments/<network>.json` (contracts/deployments/README.md): the addresses the indexer
// filters on (Challenge, Account, Missions and Economy are required: Missions holds the quests and achievements, Account the
// Cobbles spent, the XP and the packs, #1182; every deployment has an Economy since E3, and a file without one is refused, since its paid games would be
// half indexed; Collection, since E5b, is optional: without it the mints are not read and no game has a token id; so are
// Arena, #643, Vault, D-31: without it no claim of the Vault's USDC is read, and Avatar, PLAYER-RENAME: without it no name set
// on chain is read), the block it starts from, the chain id, and
// the node's URL. Nothing else of the file is used.
import { readFileSync } from "node:fs";
import { canonical } from "./events.ts";

export type Deployment = {
  network: string;
  chainId: string;
  rpcUrl: string | undefined;
  /** The first block indexed: the block of the first deploy transaction. */
  deployedBlock: number;
  challenge: string;
  /** Account (#1182): the Cobbles spent, the packs. */
  account: string;
  /** Missions (#1182): the quests, the achievements, their Cobbles and credits, the XP, and the tutorial claim. */
  missions: string;
  economy: string;
  /** Optional: a deployment before E5b has none, and its games carry no token id. */
  collection: string | undefined;
  /** Optional (#643): the PvP attacks, the defence log's. A deployment without `Arena` reads no attack. */
  arena: string | undefined;
  /** Optional (D-31): the claims of the Vault's USDC, the Vault page's history. A deployment without `Vault` reads none. */
  vault: string | undefined;
  /** Optional (PLAYER-RENAME): the names the players set, which win over the Cartridge usernames. Without `Avatar`, none. */
  avatar: string | undefined;
};

const ADDRESS = /^0x[0-9a-fA-F]{1,64}$/;

export class DeploymentError extends Error {}

/** The deployment of a parsed file; a DeploymentError says what is missing, never anything else. */
export function parseDeployment(file: unknown): Deployment {
  const doc = file as Record<string, unknown> | null;
  if (typeof doc !== "object" || doc === null) {
    throw new DeploymentError("the deployment file is not a JSON object");
  }
  const contracts = (doc.contracts ?? {}) as Record<string, { address?: unknown }>;
  const address = (name: string): string => {
    const value = contracts[name]?.address;
    if (typeof value !== "string" || !ADDRESS.test(value) || BigInt(value) === 0n) {
      throw new DeploymentError(`the deployment file has no address for ${name}`);
    }
    return canonical(value);
  };
  const block = doc.deployed_block;
  if (typeof block !== "number" || !Number.isSafeInteger(block) || block < 0) {
    throw new DeploymentError("the deployment file has no deployed_block");
  }
  const chainId = doc.chain_id;
  if (typeof chainId !== "string" || !ADDRESS.test(chainId)) {
    throw new DeploymentError("the deployment file has no chain_id");
  }
  return {
    network: typeof doc.network === "string" ? doc.network : "",
    chainId: canonical(chainId),
    rpcUrl: typeof doc.rpc_url === "string" ? doc.rpc_url : undefined,
    deployedBlock: block,
    challenge: address("Challenge"),
    // A file written before #1182 names the one `Setup` that held both: its address is read as both (`Chain` reads it once).
    ...(contracts.Account === undefined && contracts.Missions === undefined && contracts.Setup !== undefined
      ? { account: address("Setup"), missions: address("Setup") }
      : { account: address("Account"), missions: address("Missions") }),
    economy: address("Economy"),
    collection: contracts.Collection === undefined ? undefined : address("Collection"),
    arena: contracts.Arena === undefined ? undefined : address("Arena"),
    vault: contracts.Vault === undefined ? undefined : address("Vault"),
    avatar: contracts.Avatar === undefined ? undefined : address("Avatar"),
  };
}

export function readDeployment(path: string): Deployment {
  let text: string;
  try {
    text = readFileSync(path, "utf8");
  } catch {
    throw new DeploymentError(`cannot read the deployment file ${path}`);
  }
  try {
    return parseDeployment(JSON.parse(text));
  } catch (error) {
    if (error instanceof DeploymentError) throw error;
    throw new DeploymentError("the deployment file is not JSON");
  }
}

const LOCAL = /^https?:\/\/(127\.0\.0\.1|localhost|\[::1\])(:\d+)?(\/.*)?$/;

/** The deployment file's `rpc_url` as a default node: only on a local network, only at localhost. */
export function defaultRpcUrl(deployment: Deployment): string | undefined {
  return deployment.network === "devnet" &&
    deployment.rpcUrl !== undefined &&
    LOCAL.test(deployment.rpcUrl)
    ? deployment.rpcUrl
    : undefined;
}
