"""The shopping agent: read the on-chain policy, plan purchases, pay through the vault.

    python -m agent.agent              # run the default weekly grocery list
    python -m agent.agent --dry-run    # plan only, no transactions

The agent holds NO token balance and has NO token approval: the only way it can move
money is vault.payMerchant(), so the contract decides what is allowed.
"""
import argparse

from .chain import DEFAULT_RPC, Chain, VaultRevert, human
from .planner import Policy, build_offers, load_catalog, plan_purchases, print_plan


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--rpc", default=DEFAULT_RPC)
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    c = Chain(args.rpc)
    dep = c.attach()
    agent = dep["agent"]
    g = c.grant()
    print(f"Agent {agent}")
    print(f"Grant #{g['grantId']}: active={g['isActive']} remaining={human(g['remainingBudget'])} "
          f"cap={human(g['perPaymentLimit'])}")
    if not g["isActive"]:
        print("Permission is not active (revoked or expired). Nothing to do.")
        return

    catalog = load_catalog()
    addresses = {m["id"]: m["address"] for m in dep["merchants"]}
    offers = build_offers(catalog, addresses)
    policy = Policy(g["merchants"], g["perPaymentLimit"], g["remainingBudget"], g["grantId"])
    plan = plan_purchases(catalog["default_shopping_list"], offers, policy, dep["vault"])
    print_plan(plan, policy)
    if args.dry_run:
        return

    print("\nSubmitting payments to the vault...")
    for p in plan.payments:
        fn = c.vault.functions.payMerchant(p.merchant_address, p.amount, p.request_id)
        try:
            r = c.send(fn, agent)
            print(f"  PAID     {p.merchant_name:<12} {human(p.amount):>7}  block {r.blockNumber}  gas {r.gasUsed}")
        except VaultRevert as e:
            # e.g. DuplicateRequest if the agent is re-run: retries are idempotent.
            print(f"  REJECTED {p.merchant_name:<12} {human(p.amount):>7}  reason: {e.name}")

    g = c.grant()
    print(f"\nRemaining budget {human(g['remainingBudget'])} SHOP, vault balance {human(c.balance(dep['vault']))} SHOP")


if __name__ == "__main__":
    main()
