"""Merchant-side verification: a store checks on-chain that it was really paid.

    python -m agent.merchant                 # all three stores
    python -m agent.merchant --id freshmart

For every PaymentExecuted event addressed to the store, the merchant independently
checks (1) the transaction receipt succeeded, (2) the receipt contains a matching
ERC-20 Transfer from the vault to the store, and (3) the store's token balance covers
the sum received. No trust in the agent operator's server is needed.
"""
import argparse

from web3 import Web3

from .chain import DEFAULT_RPC, Chain, human

TRANSFER_TOPIC = Web3.keccak(text="Transfer(address,address,uint256)")


def verify(c: Chain, dep: dict, m: dict) -> None:
    pays = [e for e in c.events("PaymentExecuted", dep.get("deployBlock", 0)) if e["args"]["merchant"] == m["address"]]
    print(f"\n{m['name']}  ({m['address']})")
    if not pays:
        print("  no payments received")
    total = 0
    for e in pays:
        rcpt = c.w3.eth.get_transaction_receipt(e["transactionHash"])
        transfer_ok = False
        for lg in rcpt["logs"]:
            if lg["address"] == c.token.address and lg["topics"][0] == TRANSFER_TOPIC:
                frm = Web3.to_checksum_address(lg["topics"][1][-20:])
                to = Web3.to_checksum_address(lg["topics"][2][-20:])
                amt = int.from_bytes(bytes(lg["data"]), "big")
                if frm == c.vault.address and to == m["address"] and amt == e["args"]["amount"]:
                    transfer_ok = True
        status = "VERIFIED" if (rcpt["status"] == 1 and transfer_ok) else "MISMATCH"
        total += e["args"]["amount"]
        rid = e["args"]["requestId"].hex()
        rid = rid if rid.startswith("0x") else "0x" + rid
        print(f"  {status}  {human(e['args']['amount']):>7} SHOP  grant #{e['args']['grantId']}  "
              f"request {rid[:14]}..  block {e['blockNumber']}")
    bal = c.balance(m["address"])
    print(f"  received {human(total)} SHOP, on-chain balance {human(bal)} SHOP -> "
          f"{'OK' if bal >= total else 'BALANCE MISMATCH'}")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--rpc", default=DEFAULT_RPC)
    ap.add_argument("--id", help="merchant id from the catalog (default: all approved stores)")
    args = ap.parse_args()
    c = Chain(args.rpc)
    dep = c.attach()
    for m in dep["merchants"]:
        if (args.id and m["id"] == args.id) or (not args.id and m["id"] != "shadydeals"):
            verify(c, dep, m)


if __name__ == "__main__":
    main()
