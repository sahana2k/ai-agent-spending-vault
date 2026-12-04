"""Deterministic shopping planner (off-chain, no blockchain dependency).

The planner is the "intelligence" of the agent: it searches three merchant catalogs,
picks the cheapest approved offer for every item, groups items into one order per
merchant, and splits orders so each payment fits the vault's per-payment cap.

It deliberately *also* respects the policy it reads from the vault, but that is only
a courtesy: the smart contract is the real enforcement point. The attack scripts
bypass this planner entirely to show that the contract still holds.
"""
from __future__ import annotations

import hashlib
import json
from dataclasses import dataclass, field
from decimal import Decimal
from pathlib import Path
from typing import Dict, List, Optional

DECIMALS = 18
UNIT = 10**DECIMALS
CATALOG_PATH = Path(__file__).parent / "catalogs" / "merchants.json"


def to_units(price: str | Decimal) -> int:
    """'12.50' -> 12.5 * 10**18 (token base units), exact (no float rounding)."""
    return int(Decimal(price) * UNIT)


def fmt(units: int) -> str:
    return f"{Decimal(units) / UNIT:.2f}"


@dataclass(frozen=True)
class Offer:
    merchant_id: str
    merchant_name: str
    merchant_address: str
    sku: str
    name: str
    price: int  # base units


@dataclass
class Order:
    merchant_id: str
    merchant_name: str
    merchant_address: str
    lines: List[Offer] = field(default_factory=list)

    @property
    def total(self) -> int:
        return sum(o.price for o in self.lines)

    def summary(self) -> str:
        counts: Dict[str, int] = {}
        for o in self.lines:
            counts[o.name] = counts.get(o.name, 0) + 1
        return ", ".join(f"{n} x{c}" if c > 1 else n for n, c in counts.items())


@dataclass
class PaymentRequest:
    merchant_address: str
    merchant_name: str
    amount: int
    request_id: bytes  # 32 bytes
    description: str


@dataclass
class Plan:
    payments: List[PaymentRequest]
    skipped: List[str]

    @property
    def total(self) -> int:
        return sum(p.amount for p in self.payments)


@dataclass
class Policy:
    """The subset of the on-chain grant the planner needs."""
    approved_merchants: List[str]
    per_payment_limit: int
    remaining_budget: int
    grant_id: int = 1


def load_catalog(path: Path = CATALOG_PATH) -> dict:
    with open(path) as f:
        return json.load(f)


def build_offers(catalog: dict, addresses: Dict[str, str]) -> Dict[str, List[Offer]]:
    """sku -> list of offers across all merchants (addresses map merchant id -> address)."""
    offers: Dict[str, List[Offer]] = {}
    for m in catalog["merchants"]:
        addr = addresses.get(m["id"])
        if addr is None:
            continue
        for sku, p in m["products"].items():
            offers.setdefault(sku, []).append(
                Offer(m["id"], m["name"], addr, sku, p["name"], to_units(p["price"]))
            )
    return offers


def request_id(vault: str, grant_id: int, merchant: str, order_index: int, order: Order) -> bytes:
    """Deterministic 32-byte id. Re-running the agent after a crash re-creates the
    SAME ids, so the vault's duplicate-request check makes retries idempotent."""
    payload = json.dumps(
        {
            "vault": vault.lower(),
            "grant": grant_id,
            "merchant": merchant.lower(),
            "index": order_index,
            "lines": sorted(o.sku for o in order.lines),
        },
        sort_keys=True,
    )
    return hashlib.sha256(payload.encode()).digest()


def _split(order: Order, cap: int) -> List[Order]:
    """First-fit-decreasing split so each sub-order total <= cap."""
    bins: List[Order] = []
    for line in sorted(order.lines, key=lambda o: (-o.price, o.sku)):
        for b in bins:
            if b.total + line.price <= cap:
                b.lines.append(line)
                break
        else:
            bins.append(Order(order.merchant_id, order.merchant_name, order.merchant_address, [line]))
    return bins


def plan_purchases(
    shopping_list: List[dict],
    offers: Dict[str, List[Offer]],
    policy: Policy,
    vault_address: str = "0x0",
) -> Plan:
    approved = {a.lower() for a in policy.approved_merchants}
    skipped: List[str] = []
    by_merchant: Dict[str, Order] = {}

    for item in shopping_list:
        candidates = [o for o in offers.get(item["sku"], []) if o.merchant_address.lower() in approved]
        if not candidates:
            skipped.append(f"{item['sku']}: no approved merchant sells it")
            continue
        # Cheapest first; ties broken by merchant id -> fully deterministic.
        best = min(candidates, key=lambda o: (o.price, o.merchant_id))
        if best.price > policy.per_payment_limit:
            skipped.append(f"{best.name}: unit price {fmt(best.price)} exceeds per-payment cap")
            continue
        order = by_merchant.setdefault(
            best.merchant_id, Order(best.merchant_id, best.merchant_name, best.merchant_address)
        )
        order.lines.extend([best] * int(item.get("qty", 1)))

    payments: List[PaymentRequest] = []
    remaining = policy.remaining_budget
    for mid in sorted(by_merchant):
        for idx, sub in enumerate(_split(by_merchant[mid], policy.per_payment_limit)):
            if sub.total > remaining:
                skipped.append(f"{sub.merchant_name} order ({fmt(sub.total)}): would exceed remaining budget")
                continue
            remaining -= sub.total
            payments.append(
                PaymentRequest(
                    sub.merchant_address,
                    sub.merchant_name,
                    sub.total,
                    request_id(vault_address, policy.grant_id, sub.merchant_address, idx, sub),
                    sub.summary(),
                )
            )
    return Plan(payments, skipped)


def print_plan(plan: Plan, policy: Optional[Policy] = None) -> None:
    print(f"\nPlanned {len(plan.payments)} payment(s), total {fmt(plan.total)} SHOP")
    if policy:
        print(f"Policy: cap {fmt(policy.per_payment_limit)} per payment, remaining budget {fmt(policy.remaining_budget)}")
    for i, p in enumerate(plan.payments, 1):
        print(f"  {i}. {p.merchant_name:<12} {fmt(p.amount):>7}  id=0x{p.request_id.hex()[:12]}..  [{p.description}]")
    for s in plan.skipped:
        print(f"  - skipped: {s}")
