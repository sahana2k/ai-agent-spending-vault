"""Deploy MockToken + AgentSpendingVault on Anvil, fund it and create the demo grant.

    python -m agent.deploy                 # 100 SHOP budget, 30 cap, 24 h, 3 stores
    python -m agent.deploy --budget 50 --limit 20 --hours 1

Writes deployment.json (repo root and dashboard/public) for the agent and dashboard.
"""
import argparse

from .chain import DEFAULT_RPC, Chain, human, tokens, write_deployment
from .planner import load_catalog


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--rpc", default=DEFAULT_RPC)
    ap.add_argument("--fund", type=float, default=100)
    ap.add_argument("--budget", type=float, default=100)
    ap.add_argument("--limit", type=float, default=30)
    ap.add_argument("--hours", type=float, default=24)
    ap.add_argument("--no-grant", action="store_true", help="deploy + fund only (grant from the dashboard)")
    args = ap.parse_args()

    c = Chain(args.rpc)
    owner, agent = c.accounts[0], c.accounts[1]
    catalog = load_catalog()
    merchants = [
        {"id": m["id"], "name": m["name"], "address": c.accounts[m["account_index"]]}
        for m in catalog["merchants"]
    ]
    approved = [m for m in merchants if m["id"] != "shadydeals"]

    print("Deploying contracts as owner", owner)
    c.deploy(owner)
    start_block = c.w3.eth.block_number - 1
    print("  MockToken          ", c.token.address)
    print("  AgentSpendingVault ", c.vault.address)

    c.send(c.token.functions.approve(c.vault.address, 2**256 - 1), owner)
    c.send(c.vault.functions.fund(tokens(args.fund)), owner)
    print(f"Funded vault with {args.fund:g} SHOP")

    if not args.no_grant:
        expires = c.now() + int(args.hours * 3600)
        r = c.send(
            c.vault.functions.grantPermissions(
                agent, [m["address"] for m in approved], tokens(args.budget), tokens(args.limit), expires
            ),
            owner,
        )
        g = c.grant()
        print(f"Grant #{g['grantId']}: agent {agent}")
        print(f"  budget {human(g['budget'])}  cap {human(g['perPaymentLimit'])}  expires in {args.hours:g} h")
        print(f"  approved: {', '.join(m['name'] for m in approved)}  (gas {r.gasUsed})")

    write_deployment(
        {
            "rpcUrl": args.rpc,
            "chainId": c.w3.eth.chain_id,
            "token": c.token.address,
            "vault": c.vault.address,
            "owner": owner,
            "agent": agent,
            "merchants": merchants,
            "deployBlock": start_block,
        }
    )
    print("Wrote deployment.json and dashboard/public/deployment.json")


if __name__ == "__main__":
    main()
