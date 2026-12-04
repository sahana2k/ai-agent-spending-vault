// Chain access layer for the dashboard (ethers v6).
// Every rule is enforced by the contract; the dashboard only reads state and
// submits owner transactions, so it never needs to be trusted.
import {
  BrowserProvider,
  Contract,
  JsonRpcProvider,
  JsonRpcSigner,
  formatUnits,
  parseUnits,
} from "ethers";
import vaultAbi from "../abi/AgentSpendingVault.json";
import tokenAbi from "../abi/MockToken.json";

export type Merchant = { id: string; name: string; address: string };

export type Deployment = {
  rpcUrl: string;
  chainId: number;
  token: string;
  vault: string;
  owner: string;
  agent: string;
  merchants: Merchant[];
  deployBlock: number;
};

export type GrantView = {
  grantId: number;
  agent: string;
  budget: bigint;
  remaining: bigint;
  cap: bigint;
  expiresAt: number;
  active: boolean;
  revoked: boolean;
  usable: boolean;
  merchants: string[];
};

export type ActivityRow = {
  block: number;
  tx: string;
  kind: string;
  detail: string;
};

export type Snapshot = {
  block: number;
  now: number;
  vaultBalance: bigint;
  grant: GrantView;
  merchantBalances: Record<string, bigint>;
  activity: ActivityRow[];
};

export const fmt = (v: bigint, dp = 2) => Number(formatUnits(v, 18)).toFixed(dp);
export const units = (s: string) => parseUnits(s || "0", 18);
export const short = (a: string) => (a ? `${a.slice(0, 6)}…${a.slice(-4)}` : "");

export async function loadDeployment(): Promise<Deployment> {
  const res = await fetch("/deployment.json", { cache: "no-store" });
  if (!res.ok) throw new Error("deployment.json not found – run `python -m agent.deploy`");
  return res.json();
}

/** Connection to the chain plus a signer for the selected account. */
export class VaultClient {
  readonly provider: JsonRpcProvider | BrowserProvider;
  readonly dep: Deployment;
  signer: JsonRpcSigner | null = null;
  account = "";

  constructor(dep: Deployment, provider: JsonRpcProvider | BrowserProvider) {
    this.dep = dep;
    this.provider = provider;
  }

  static anvil(dep: Deployment) {
    return new VaultClient(dep, new JsonRpcProvider(dep.rpcUrl));
  }

  static async wallet(dep: Deployment) {
    const eth = (window as unknown as { ethereum?: unknown }).ethereum;
    if (!eth) throw new Error("No injected wallet found (install MetaMask) – or use Anvil accounts.");
    const p = new BrowserProvider(eth as never);
    await p.send("eth_requestAccounts", []);
    const c = new VaultClient(dep, p);
    c.signer = await p.getSigner();
    c.account = await c.signer.getAddress();
    return c;
  }

  async useAccount(address: string) {
    this.signer = await (this.provider as JsonRpcProvider).getSigner(address);
    this.account = address;
  }

  vault(write = false) {
    return new Contract(this.dep.vault, vaultAbi, write && this.signer ? this.signer : this.provider);
  }

  token(write = false) {
    return new Contract(this.dep.token, tokenAbi, write && this.signer ? this.signer : this.provider);
  }

  // ------------------------------------------------------------------ reads
  async snapshot(): Promise<Snapshot> {
    const v = this.vault();
    const t = this.token();
    const [blk, g, gid, merchants, usable, bal] = await Promise.all([
      this.provider.getBlock("latest"),
      v.getCurrentGrant(),
      v.currentGrantId(),
      v.getMerchants(),
      v.isPermissionActive(),
      v.getVaultBalance(),
    ]);
    const merchantBalances: Record<string, bigint> = {};
    await Promise.all(
      this.dep.merchants.map(async (m) => {
        merchantBalances[m.address] = await t.balanceOf(m.address);
      }),
    );
    return {
      block: blk?.number ?? 0,
      now: blk?.timestamp ?? Math.floor(Date.now() / 1000),
      vaultBalance: bal,
      grant: {
        grantId: Number(gid),
        agent: g.agent,
        budget: g.budget,
        remaining: g.remainingBudget,
        cap: g.perPaymentLimit,
        expiresAt: Number(g.expiresAt),
        active: g.active,
        revoked: g.revoked,
        usable,
        merchants: [...merchants],
      },
      merchantBalances,
      activity: await this.activity(),
    };
  }

  /** Decode every vault event since deployment (newest first). */
  async activity(): Promise<ActivityRow[]> {
    const v = this.vault();
    const logs = await this.provider.getLogs({
      address: this.dep.vault,
      fromBlock: this.dep.deployBlock || 0,
      toBlock: "latest",
    });
    const name = (a: string) =>
      this.dep.merchants.find((m) => m.address.toLowerCase() === a.toLowerCase())?.name ?? short(a);
    const rows: ActivityRow[] = [];
    for (const log of logs) {
      const p = v.interface.parseLog({ topics: [...log.topics], data: log.data });
      if (!p) continue;
      const a = p.args;
      let detail = "";
      switch (p.name) {
        case "VaultFunded":
          detail = `+${fmt(a.amount)} SHOP deposited`;
          break;
        case "PermissionsGranted":
          detail = `Grant #${a.grantId}: budget ${fmt(a.budget)}, cap ${fmt(a.perPaymentLimit)}, agent ${short(a.agent)}`;
          break;
        case "MerchantApproved":
          detail = `Grant #${a.grantId} allows ${name(a.merchant)}`;
          break;
        case "PaymentExecuted":
          detail = `${fmt(a.amount)} SHOP → ${name(a.merchant)} (request ${String(a.requestId).slice(0, 10)}…)`;
          break;
        case "PermissionsRevoked":
          detail = `Grant #${a.grantId} revoked`;
          break;
        case "TokensWithdrawn":
          detail = `${fmt(a.amount)} SHOP returned to owner`;
          break;
        case "SignedGrantActivated":
          detail = `Grant #${a.grantId} from signed nonce ${a.nonce}, relayed by ${short(a.submitter)}`;
          break;
        case "NonceInvalidated":
          detail = `Signed authorization nonce ${a.nonce} cancelled`;
          break;
      }
      rows.push({ block: log.blockNumber, tx: log.transactionHash, kind: p.name, detail });
    }
    return rows.reverse();
  }

  // ------------------------------------------------------------------ owner writes
  async fund(amount: string) {
    const value = units(amount);
    const allowance: bigint = await this.token().allowance(this.account, this.dep.vault);
    if (allowance < value) await (await this.token(true).approve(this.dep.vault, value)).wait();
    return (await this.vault(true).fund(value)).wait();
  }

  async grant(agent: string, merchants: string[], budget: string, cap: string, hours: number, now: number) {
    const expires = BigInt(now + Math.round(hours * 3600));
    return (await this.vault(true).grantPermissions(agent, merchants, units(budget), units(cap), expires)).wait();
  }

  async revoke() {
    return (await this.vault(true).revokePermissions()).wait();
  }

  async withdraw(amount: string) {
    return (await this.vault(true).withdrawUnused(units(amount))).wait();
  }

  async cancelNonce(nonce: number) {
    return (await this.vault(true).invalidateNonce(nonce)).wait();
  }

  /** Owner signs an EIP-712 grant off-chain (no gas, no transaction). */
  async signGrant(agent: string, merchants: string[], budget: string, cap: string, hours: number, nonce: number, now: number) {
    if (!this.signer) throw new Error("Connect an account first");
    const message = {
      agent,
      token: this.dep.token,
      merchants,
      budget: units(budget),
      perPaymentLimit: units(cap),
      expiresAt: BigInt(now + Math.round(hours * 3600)),
      nonce: BigInt(nonce),
      deadline: BigInt(now + 3600),
    };
    const domain = { name: "AgentSpendingVault", version: "1", chainId: this.dep.chainId, verifyingContract: this.dep.vault };
    const types = {
      GrantAuthorization: [
        { name: "agent", type: "address" },
        { name: "token", type: "address" },
        { name: "merchants", type: "address[]" },
        { name: "budget", type: "uint256" },
        { name: "perPaymentLimit", type: "uint256" },
        { name: "expiresAt", type: "uint64" },
        { name: "nonce", type: "uint256" },
        { name: "deadline", type: "uint256" },
      ],
    };
    const signature = await this.signer.signTypedData(domain, types, message);
    return { message, signature };
  }

  /** Anyone (here: the agent account) relays the owner's signature on-chain. */
  async activateSigned(m: Awaited<ReturnType<VaultClient["signGrant"]>>["message"], signature: string) {
    return (
      await this.vault(true).activateSignedGrant(
        m.agent, m.merchants, m.budget, m.perPaymentLimit, m.expiresAt, m.nonce, m.deadline, signature,
      )
    ).wait();
  }

  // ------------------------------------------------------------------ agent write (for live demos)
  async pay(merchant: string, amount: string, requestId: string) {
    return (await this.vault(true).payMerchant(merchant, units(amount), requestId)).wait();
  }
}

/** Human-readable reason for a failed transaction (custom error name when available). */
export function reason(e: unknown): string {
  const err = e as { revert?: { name?: string; args?: unknown[] }; shortMessage?: string; reason?: string; message?: string };
  if (err?.revert?.name) return err.revert.name;
  return err?.reason ?? err?.shortMessage ?? err?.message ?? String(e);
}
