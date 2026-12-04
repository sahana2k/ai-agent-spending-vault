"""Owner controls from the command line (the dashboard offers the same actions).

    python -m agent.owner status
    python -m agent.owner revoke
    python -m agent.owner withdraw 20
    python -m agent.owner fund 50
    python -m agent.owner grant --budget 60 --limit 20 --hours 2 --merchants freshmart greengrocer
    python -m agent.owner expire          # Anvil time-travel past the grant expiry
    python -m agent.owner sign-grant --budget 60 --limit 20 --hours 2 --nonce 1
        # owner signs an EIP-712 grant OFF-CHAIN; the agent (relayer) activates it and pays gas
    python -m agent.owner cancel-nonce 2
"""
import argparse
import json
import time

from .chain import ANVIL_KEYS, DEFAULT_RPC, Chain, VaultRevert, human, tokens


def show(c: Chain, dep: dict) -> None:
    g = c.grant()
    left = g["expiresAt"] - c.now()
    names = {m["address"]: m["name"] for m in dep["merchants"]}
    print(f"Vault {dep['vault']}   balance {human(c.balance(dep['vault']))} SHOP")
    print(f"Grant #{g['grantId']}  agent {g['agent']}")
    print(f"  active={g['isActive']}  revoked={g['revoked']}  expires in {max(left, 0) // 60} min")
    print(f"  budget {human(g['budget'])}  spent {human(g['budget'] - g['remainingBudget'])}  "
          f"remaining {human(g['remainingBudget'])}  cap {human(g['perPaymentLimit'])}")
    print(f"  merchants: {', '.join(names.get(m, m) for m in g['merchants'])}")


def typed_grant(c: Chain, dep: dict, agent, merchants, budget, limit, expires, nonce, deadline) -> dict:
    return {
        "types": {
            "EIP712Domain": [
                {"name": "name", "type": "string"}, {"name": "version", "type": "string"},
                {"name": "chainId", "type": "uint256"}, {"name": "verifyingContract", "type": "address"},
            ],
            "GrantAuthorization": [
                {"name": "agent", "type": "address"}, {"name": "token", "type": "address"},
                {"name": "merchants", "type": "address[]"}, {"name": "budget", "type": "uint256"},
                {"name": "perPaymentLimit", "type": "uint256"}, {"name": "expiresAt", "type": "uint64"},
                {"name": "nonce", "type": "uint256"}, {"name": "deadline", "type": "uint256"},
            ],
        },
        "primaryType": "GrantAuthorization",
        "domain": {"name": "AgentSpendingVault", "version": "1", "chainId": c.w3.eth.chain_id,
                   "verifyingContract": dep["vault"]},
        "message": {"agent": agent, "token": dep["token"], "merchants": merchants, "budget": budget,
                    "perPaymentLimit": limit, "expiresAt": expires, "nonce": nonce, "deadline": deadline},
    }


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("action", choices=["status", "revoke", "withdraw", "fund", "grant", "expire", "sign-grant", "cancel-nonce"])
    ap.add_argument("amount", nargs="?", type=float)
    ap.add_argument("--rpc", default=DEFAULT_RPC)
    ap.add_argument("--budget", type=float, default=60)
    ap.add_argument("--limit", type=float, default=20)
    ap.add_argument("--hours", type=float, default=2)
    ap.add_argument("--nonce", type=int, default=1)
    ap.add_argument("--merchants", nargs="*", default=["freshmart", "greengrocer", "cornerstore"])
    args = ap.parse_args()

    c = Chain(args.rpc)
    dep = c.attach()
    owner, agent = dep["owner"], dep["agent"]
    ids = {m["id"]: m["address"] for m in dep["merchants"]}
    v = c.vault.functions
    try:
        if args.action == "status":
            pass
        elif args.action == "revoke":
            r = c.send(v.revokePermissions(), owner)
            print(f"Revoked grant (gas {r.gasUsed}). Payments mined after this block revert.")
        elif args.action == "withdraw":
            r = c.send(v.withdrawUnused(tokens(args.amount)), owner)
            print(f"Withdrew {args.amount:g} SHOP to owner (gas {r.gasUsed})")
        elif args.action == "fund":
            r = c.send(v.fund(tokens(args.amount)), owner)
            print(f"Funded {args.amount:g} SHOP (gas {r.gasUsed})")
        elif args.action == "grant":
            ms = [ids[m] for m in args.merchants]
            r = c.send(v.grantPermissions(agent, ms, tokens(args.budget), tokens(args.limit),
                                          c.now() + int(args.hours * 3600)), owner)
            print(f"New grant created (gas {r.gasUsed}); old allowlist and request ids no longer apply")
        elif args.action == "expire":
            g = c.grant()
            c.advance_time(max(g["expiresAt"] - c.now(), 0) + 1)
            print("Advanced Anvil clock past expiry.")
        elif args.action == "cancel-nonce":
            r = c.send(v.invalidateNonce(int(args.amount)), owner)
            print(f"Nonce {int(args.amount)} cancelled (gas {r.gasUsed})")
        elif args.action == "sign-grant":
            from eth_account import Account
            from eth_account.messages import encode_typed_data

            ms = [ids[m] for m in args.merchants]
            expires = c.now() + int(args.hours * 3600)
            deadline = c.now() + 3600
            data = typed_grant(c, dep, agent, ms, tokens(args.budget), tokens(args.limit), expires, args.nonce, deadline)
            signed = Account.sign_message(encode_typed_data(full_message=data), private_key=ANVIL_KEYS[0])
            sig = bytes(signed.signature)
            # Cross-check the wallet-side digest against the contract's own EIP-712 digest.
            onchain = c.vault.functions.hashGrantAuthorization(agent, ms, tokens(args.budget), tokens(args.limit),
                                                               expires, args.nonce, deadline).call()
            local = getattr(signed, "message_hash", None) or getattr(signed, "messageHash")
            assert bytes(onchain) == bytes(local), "EIP-712 digest mismatch"
            print("Owner signed off-chain (no gas):", json.dumps(data["message"], default=str)[:160], "...")
            time.sleep(0.2)
            r = c.send(v.activateSignedGrant(agent, ms, tokens(args.budget), tokens(args.limit), expires,
                                             args.nonce, deadline, sig), agent)
            print(f"Agent relayed the signed grant (agent paid gas {r.gasUsed}).")
            try:
                c.send(v.activateSignedGrant(agent, ms, tokens(args.budget), tokens(args.limit), expires,
                                             args.nonce, deadline, sig), agent)
            except VaultRevert as e:
                print(f"Replaying the same signature -> blocked: {e.name}")
    except VaultRevert as e:
        print(f"Rejected by vault: {e.name}")
    show(c, dep)


if __name__ == "__main__":
    main()
