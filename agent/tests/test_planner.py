"""Unit tests for the off-chain planner (no blockchain needed): `pytest agent/tests`."""
from agent.planner import (
    Policy, build_offers, fmt, load_catalog, plan_purchases, to_units,
)

ADDR = {
    "freshmart": "0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC",
    "greengrocer": "0x90F79bf6EB2c4f870365E785982E1f101E93b906",
    "cornerstore": "0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65",
    "shadydeals": "0x9965507D1a55bcC2695C58ba16FB37d819B0A4dc",
}
APPROVED = [ADDR["freshmart"], ADDR["greengrocer"], ADDR["cornerstore"]]


def _plan(shopping=None, cap="30", budget="100", approved=APPROVED):
    cat = load_catalog()
    offers = build_offers(cat, ADDR)
    pol = Policy(approved, to_units(cap), to_units(budget))
    return plan_purchases(shopping or cat["default_shopping_list"], offers, pol, "0xVault")


def test_default_list_respects_cap_and_budget():
    plan = _plan()
    assert all(p.amount <= to_units("30") for p in plan.payments)
    assert plan.total <= to_units("100")
    assert fmt(plan.total) == "89.00"
    assert len(plan.payments) == 4  # FreshMart order is split in two


def test_only_approved_merchants_are_paid():
    plan = _plan()
    paid = {p.merchant_address for p in plan.payments}
    assert paid <= set(APPROVED)
    assert ADDR["shadydeals"] not in paid


def test_cheapest_offer_wins():
    plan = _plan([{"sku": "eggs-12", "qty": 1}])
    assert plan.payments[0].merchant_name == "GreenGrocer"  # 3.20 < 3.60
    assert plan.payments[0].amount == to_units("3.20")


def test_item_above_cap_is_skipped():
    plan = _plan([{"sku": "tv-55in", "qty": 1}])
    assert plan.payments == []
    assert "exceeds per-payment cap" in plan.skipped[0]


def test_budget_exhaustion_skips_orders():
    plan = _plan(budget="20")
    assert plan.total <= to_units("20")
    assert any("remaining budget" in s for s in plan.skipped)


def test_unsold_item_reported():
    plan = _plan([{"sku": "caviar", "qty": 1}])
    assert plan.skipped == ["caviar: no approved merchant sells it"]


def test_request_ids_are_deterministic_and_unique():
    a, b = _plan(), _plan()
    ids_a = [p.request_id for p in a.payments]
    assert ids_a == [p.request_id for p in b.payments]  # idempotent retries
    assert len(set(ids_a)) == len(ids_a)
    assert all(len(i) == 32 for i in ids_a)


def test_revoked_merchant_removed_from_policy():
    plan = _plan(approved=[ADDR["greengrocer"]])
    assert {p.merchant_name for p in plan.payments} == {"GreenGrocer"}
