import { useCallback, useEffect, useMemo, useState } from "react";
import { id as labelToId } from "ethers";
import {
  Deployment, Snapshot, VaultClient, fmt, loadDeployment, reason, short,
} from "./lib/vault";

type Toast = { kind: "ok" | "err"; text: string };
type Signed = Awaited<ReturnType<VaultClient["signGrant"]>>;

const ATTACKER = "0x9965507D1a55bcC2695C58ba16FB37d819B0A4dc";

function timeLeft(seconds: number) {
  if (seconds <= 0) return "expired";
  const h = Math.floor(seconds / 3600);
  const m = Math.floor((seconds % 3600) / 60);
  return h > 0 ? `${h} h ${m} min` : `${m} min ${seconds % 60}s`;
}

export default function App() {
  const [dep, setDep] = useState<Deployment | null>(null);
  const [client, setClient] = useState<VaultClient | null>(null);
  const [snap, setSnap] = useState<Snapshot | null>(null);
  const [toast, setToast] = useState<Toast | null>(null);
  const [busy, setBusy] = useState(false);
  const [loadErr, setLoadErr] = useState("");

  // form state
  const [fundAmt, setFundAmt] = useState("50");
  const [wdAmt, setWdAmt] = useState("10");
  const [agent, setAgent] = useState("");
  const [picked, setPicked] = useState<string[]>([]);
  const [budget, setBudget] = useState("100");
  const [cap, setCap] = useState("30");
  const [hours, setHours] = useState("24");
  const [nonce, setNonce] = useState("1");
  const [signed, setSigned] = useState<Signed | null>(null);
  const [payTo, setPayTo] = useState("");
  const [payAmt, setPayAmt] = useState("10");
  const [payLabel, setPayLabel] = useState("order-1");

  useEffect(() => {
    loadDeployment()
      .then(async (d) => {
        setDep(d);
        setAgent(d.agent);
        setPicked(d.merchants.filter((m) => m.id !== "shadydeals").map((m) => m.address));
        setPayTo(d.merchants[0]?.address ?? "");
        const c = VaultClient.anvil(d);
        await c.useAccount(d.owner);
        setClient(c);
      })
      .catch((e) => setLoadErr(String(e.message ?? e)));
  }, []);

  const refresh = useCallback(async () => {
    if (!client) return;
    try {
      setSnap(await client.snapshot());
      setLoadErr("");
    } catch (e) {
      setLoadErr(`Cannot read the vault: ${reason(e)}. Is Anvil running and deployment.json current?`);
    }
  }, [client]);

  useEffect(() => {
    refresh();
    const t = setInterval(refresh, 2500);
    return () => clearInterval(t);
  }, [refresh]);

  const run = async (label: string, fn: () => Promise<unknown>) => {
    setBusy(true);
    try {
      const r = (await fn()) as { gasUsed?: bigint } | undefined;
      setToast({ kind: "ok", text: `${label} ✓${r?.gasUsed ? ` (gas ${r.gasUsed})` : ""}` });
    } catch (e) {
      setToast({ kind: "err", text: `${label} rejected: ${reason(e)}` });
    } finally {
      setBusy(false);
      refresh();
    }
  };

  const switchAccount = async (addr: string) => {
    if (!client || !dep) return;
    if (addr === "wallet") {
      try {
        setClient(await VaultClient.wallet(dep));
      } catch (e) {
        setToast({ kind: "err", text: reason(e) });
      }
      return;
    }
    const c = VaultClient.anvil(dep);
    await c.useAccount(addr);
    setClient(c);
  };

  const role = useMemo(() => {
    if (!client || !dep) return "";
    const a = client.account.toLowerCase();
    if (a === dep.owner.toLowerCase()) return "Owner";
    if (snap && a === snap.grant.agent.toLowerCase()) return "Agent";
    if (dep.merchants.some((m) => m.address.toLowerCase() === a)) return "Merchant";
    return "Outsider";
  }, [client, dep, snap]);

  const merchantName = (a: string) =>
    dep?.merchants.find((m) => m.address.toLowerCase() === a.toLowerCase())?.name ?? short(a);

  if (loadErr && !snap) return <div className="page"><div className="card error">{loadErr}</div></div>;
  if (!dep || !client || !snap) return <div className="page"><p className="muted">Connecting to the local chain…</p></div>;

  const g = snap.grant;
  const spent = g.budget - g.remaining;
  const pct = g.budget > 0n ? Number((spent * 1000n) / g.budget) / 10 : 0;
  const status = g.grantId === 0 ? "No grant" : g.revoked ? "Revoked" : !g.usable ? "Expired" : "Active";

  return (
    <div className="page">
      <header>
        <div>
          <h1>Agent Spending Vault</h1>
          <p className="muted">On-chain spending permissions for an AI shopping agent · chain {dep.chainId} · block {snap.block}</p>
        </div>
        <div className="account">
          <label>Acting as</label>
          <select value={client.account} onChange={(e) => switchAccount(e.target.value)} disabled={busy}>
            <option value={dep.owner}>Owner · {short(dep.owner)}</option>
            <option value={dep.agent}>Agent · {short(dep.agent)}</option>
            <option value={ATTACKER}>Attacker · {short(ATTACKER)}</option>
            <option value="wallet">Browser wallet (MetaMask)…</option>
          </select>
          <span className={`role role-${role.toLowerCase()}`}>{role}</span>
        </div>
      </header>

      {toast && (
        <div className={`toast ${toast.kind}`} onClick={() => setToast(null)}>
          {toast.text}
        </div>
      )}

      <section className="stats">
        <div className="card stat">
          <span className="label">Vault balance</span>
          <span className="value">{fmt(snap.vaultBalance)}<small> SHOP</small></span>
        </div>
        <div className="card stat">
          <span className="label">Grant #{g.grantId} budget</span>
          <span className="value">{fmt(g.remaining)}<small> / {fmt(g.budget)} left</small></span>
          <div className="bar"><div style={{ width: `${pct}%` }} /></div>
          <span className="muted">{fmt(spent)} spent ({pct}%)</span>
        </div>
        <div className="card stat">
          <span className="label">Per-payment cap</span>
          <span className="value">{fmt(g.cap)}<small> SHOP</small></span>
        </div>
        <div className="card stat">
          <span className="label">Status</span>
          <span className={`pill pill-${status.replace(" ", "").toLowerCase()}`}>{status}</span>
          <span className="muted">{g.grantId ? timeLeft(g.expiresAt - snap.now) : "—"}</span>
        </div>
      </section>

      <section className="grid">
        <div className="card">
          <h2>Current policy</h2>
          <dl>
            <dt>Agent</dt><dd className="mono">{g.agent}</dd>
            <dt>Approved merchants</dt>
            <dd>{g.merchants.length ? g.merchants.map((m) => <span key={m} className="chip">{merchantName(m)}</span>) : "—"}</dd>
            <dt>Expires</dt><dd>{g.expiresAt ? new Date(g.expiresAt * 1000).toLocaleString() : "—"}</dd>
          </dl>
          <h3>Merchant balances</h3>
          <table>
            <tbody>
              {dep.merchants.map((m) => (
                <tr key={m.address}>
                  <td>{m.name}</td>
                  <td className="num">{fmt(snap.merchantBalances[m.address] ?? 0n)} SHOP</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>

        <div className="card">
          <h2>Owner controls</h2>
          <div className="row">
            <input value={fundAmt} onChange={(e) => setFundAmt(e.target.value)} />
            <button disabled={busy} onClick={() => run("Fund", () => client.fund(fundAmt))}>Fund vault</button>
          </div>
          <div className="row">
            <input value={wdAmt} onChange={(e) => setWdAmt(e.target.value)} />
            <button disabled={busy} className="secondary" onClick={() => run("Withdraw", () => client.withdraw(wdAmt))}>Withdraw unused</button>
          </div>
          <button disabled={busy} className="danger wide" onClick={() => run("Revoke", () => client.revoke())}>
            Revoke agent permission
          </button>

          <h3>New grant</h3>
          <label>Agent address</label>
          <input className="mono" value={agent} onChange={(e) => setAgent(e.target.value)} />
          <label>Approved merchants</label>
          <div className="checks">
            {dep.merchants.map((m) => (
              <label key={m.address} className="check">
                <input
                  type="checkbox"
                  checked={picked.includes(m.address)}
                  onChange={(e) =>
                    setPicked(e.target.checked ? [...picked, m.address] : picked.filter((x) => x !== m.address))
                  }
                />
                {m.name}
              </label>
            ))}
          </div>
          <div className="three">
            <div><label>Budget</label><input value={budget} onChange={(e) => setBudget(e.target.value)} /></div>
            <div><label>Cap / payment</label><input value={cap} onChange={(e) => setCap(e.target.value)} /></div>
            <div><label>Valid (hours)</label><input value={hours} onChange={(e) => setHours(e.target.value)} /></div>
          </div>
          <button disabled={busy} className="wide"
            onClick={() => run("Grant", () => client.grant(agent, picked, budget, cap, Number(hours), snap.now))}>
            Grant permission (owner transaction)
          </button>
          <div className="row">
            <input value={nonce} onChange={(e) => setNonce(e.target.value)} title="EIP-712 nonce" />
            <button disabled={busy} className="secondary"
              onClick={() => run("Sign EIP-712 grant", async () => {
                setSigned(await client.signGrant(agent, picked, budget, cap, Number(hours), Number(nonce), snap.now));
              })}>
              Sign off-chain (EIP-712)
            </button>
          </div>
          {signed && (
            <div className="signed">
              <span className="mono">sig {signed.signature.slice(0, 18)}…</span>
              <button disabled={busy}
                onClick={() => run("Relay signed grant", async () => {
                  const relayer = VaultClient.anvil(dep);
                  await relayer.useAccount(dep.agent);
                  return relayer.activateSigned(signed.message, signed.signature);
                })}>
                Relay as agent
              </button>
              <button disabled={busy} className="secondary"
                onClick={() => run("Cancel nonce", () => client.cancelNonce(Number(nonce)))}>
                Cancel nonce
              </button>
            </div>
          )}
        </div>

        <div className="card">
          <h2>Try a payment</h2>
          <p className="muted">Switch “Acting as” to Agent or Attacker. The vault decides; the UI does not pre-check.</p>
          <label>Merchant</label>
          <select value={payTo} onChange={(e) => setPayTo(e.target.value)}>
            {dep.merchants.map((m) => <option key={m.address} value={m.address}>{m.name}</option>)}
          </select>
          <div className="three">
            <div><label>Amount</label><input value={payAmt} onChange={(e) => setPayAmt(e.target.value)} /></div>
            <div className="span2"><label>Request label (hashed to bytes32)</label><input value={payLabel} onChange={(e) => setPayLabel(e.target.value)} /></div>
          </div>
          <button disabled={busy} className="wide"
            onClick={() => run(`Pay ${payAmt} to ${merchantName(payTo)}`, () => client.pay(payTo, payAmt, labelToId(payLabel)))}>
            payMerchant()
          </button>
        </div>
      </section>

      <section className="card">
        <h2>On-chain activity</h2>
        <table className="activity">
          <thead><tr><th>Block</th><th>Event</th><th>Details</th><th>Tx</th></tr></thead>
          <tbody>
            {snap.activity.length === 0 && <tr><td colSpan={4} className="muted">No events yet</td></tr>}
            {snap.activity.map((r, i) => (
              <tr key={`${r.tx}-${i}`}>
                <td>{r.block}</td>
                <td><span className={`ev ev-${r.kind}`}>{r.kind}</span></td>
                <td>{r.detail}</td>
                <td className="mono">{short(r.tx)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </section>
    </div>
  );
}
