# Blockchain-Enforced Spending Permissions for AI Agents

**CSE 540 · Team 4 · Fall 2026 B (ASU)**
Pradnya Sanjeev Nidagundi · Mahima Ramdas Bhat · Yash Ravindra Charde · Sahana Jayasimha Holkal

An AI shopping agent can search catalogs and decide what to buy, but handing it a wallet
means a bug, a prompt-injection or a stolen key can spend everything. This project puts a
**Solidity vault** between the user's funds and the agent. The agent can only call
`payMerchant()`, and the contract checks, **before any token moves**, that:

| Rule | Enforced by |
|---|---|
| Caller is the authorized agent | `NotAgent` |
| Grant exists, not revoked | `GrantInactive` |
| Before the expiry time | `GrantExpired` |
| Recipient is on this grant's merchant allowlist | `MerchantNotApproved` |
| Request id is non-zero and unused in this grant (replay protection) | `RequestIdRequired`, `DuplicateRequest` |
| Amount > 0 and ≤ per-payment cap | `InvalidAmount`, `PaymentLimitExceeded` |
| Amount ≤ remaining cumulative budget | `BudgetExceeded` |
| Vault holds enough tokens | `InsufficientVaultBalance` |

Only the owner can fund, grant, revoke, withdraw or cancel signatures. An owner can also
**sign a grant off-chain (EIP-712)** so the agent's operator activates it and pays the gas;
nonces make every signature single-use, and the domain binds it to one chain and one vault.

Demo scenario (from the proposal): a grocery agent with a **100 SHOP budget, 30 SHOP cap,
three approved stores, valid 24 h**.

![Dashboard](docs/img/dashboard-preview.png)

---

## 1. Architecture

```text
            ┌──────────────────────── off-chain ─────────────────────────┐
            │ React dashboard (owner)          Python agent              │
            │  fund / grant / revoke /          planner.py: search 3     │
            │  withdraw / sign EIP-712          catalogs, cheapest offer,│
            │  live balances + event history    split orders ≤ cap,      │
            │                                   deterministic request ids│
            └───────┬───────────────────────────────────┬────────────────┘
       owner txs    │                                   │ payMerchant(m, amt, id)
                    ▼                                   ▼
            ┌──────────────── on-chain (Anvil / any EVM) ────────────────┐
            │ AgentSpendingVault.sol                                     │
            │  RBAC: owner | agent | anyone(relays signed grant)         │
            │  checks → effects → SafeERC20 transfer → PaymentExecuted   │
            │  grant-scoped allowlist + replay maps, nonReentrant        │
            │                 │ holds                                    │
            │ MockToken (ERC-20, 18 decimals, test only)                 │
            └─────────────────┬──────────────────────────────────────────┘
                              ▼ ERC-20 Transfer
              Merchants verify receipts + Transfer logs (merchant.py)
```

## 2. Repository layout

```text
contracts/
  AgentSpendingVault.sol        vault: RBAC, policy checks, EIP-712 signed grants
  interfaces/IAgentSpendingVault.sol  struct, events, custom errors, external API
  MockToken.sol                 test ERC-20 ("SHOP")
test/                           Foundry tests (76 tests: unit, signed grants,
  BaseVaultTest.sol             security, fuzz, invariants)
  AgentSpendingVault.t.sol      45 unit tests: every rule, positive + negative
  SignedGrant.t.sol             15 EIP-712 tests: replay, cancel, wrong chain/vault...
  Security.t.sol                re-entrancy via hook token, false-returning token
  Invariant.t.sol               6 fuzz tests + 5 stateful invariants (handler)
  mocks/TestTokens.sol          malicious tokens / merchants for the tests
agent/                          Python (web3.py) agent + merchant simulator
  planner.py                    deterministic shopping logic (pure Python)
  chain.py                      web3 adapter, custom-error decoding
  deploy.py  agent.py  merchant.py  owner.py   CLIs
  catalogs/merchants.json       3 stores + 1 attacker-controlled shop
  tests/test_planner.py         pytest unit tests (8)
dashboard/                      React + TypeScript + ethers v6 owner dashboard
abi/                            pre-built ABI + bytecode (used if out/ is missing)
docs/                           design, test plan, results (gas, tests, mutation)
scripts/demo.sh                 end-to-end demo in one command
```

## 3. Setup

Requirements: **Foundry** (`forge`, `anvil`), **Python 3.10+**, **Node 18+**.

```bash
git clone https://github.com/sahana2k/ai-agent-spending-vault.git
cd ai-agent-spending-vault
git submodule update --init --recursive        # OpenZeppelin v4.9.6 + forge-std

forge build
forge test                       # 76 tests
forge test --gas-report          # gas per function
python3 -m venv .venv && source .venv/bin/activate
pip install -r agent/requirements.txt
pytest agent/tests               # 8 planner tests
cd dashboard && npm install && cd ..
```

## 4. Running the demo

```bash
# terminal 1 – local chain (test accounts only; never real keys)
anvil

# terminal 2 – deploy, fund 100 SHOP, grant 100 budget / 30 cap / 24 h / 3 stores
python -m agent.deploy

# terminal 3 – owner dashboard at http://localhost:5173
cd dashboard && npm run dev

# terminal 2 – the agent shops (4 payments, 89.00 SHOP)
python -m agent.agent
python -m agent.merchant          # stores verify receipts + Transfer logs on-chain
python -m agent.owner status      # inspect the remaining budget and vault balance
python -m agent.owner revoke      # or click "Revoke" in the dashboard
python -m agent.agent             # -> permission not active
python -m agent.owner sign-grant --budget 60 --limit 20 --nonce 1   # EIP-712 + replay demo
python -m agent.owner expire      # time-travel past expiry -> GrantExpired
```

`scripts/demo.sh` runs the whole sequence against a running Anvil.

**Accounts (Anvil defaults):** #0 owner, #1 agent, #2 FreshMart, #3 GreenGrocer,
#4 CornerStore, #5 ShadyDeals (attacker), #6 stranger.
Amounts are in token base units (18 decimals). Gas is paid in ETH and is **separate** from
the token budget.

## 5. Contract API

```solidity
// owner
fund(uint256 amount)
grantPermissions(address agent, address[] merchants, uint256 budget, uint256 perPaymentLimit, uint64 expiresAt)
revokePermissions()
withdrawUnused(uint256 amount)
invalidateNonce(uint256 nonce)
// anyone (owner-signed, EIP-712)
activateSignedGrant(agent, merchants, budget, perPaymentLimit, expiresAt, nonce, deadline, bytes signature)
// agent
payMerchant(address merchant, uint256 amount, bytes32 requestId)
// views
getCurrentGrant(), currentGrantId(), getMerchants(), isPermissionActive(), isMerchantApproved(a),
getVaultBalance(), totalSpent(), paymentCount(grantId), usedRequestId(grantId,id), nonceUsed(n),
hashGrantAuthorization(...), domainSeparator()
```

Events: `VaultFunded`, `PermissionsGranted`, `MerchantApproved`, `PaymentExecuted`,
`PermissionsRevoked`, `TokensWithdrawn`, `SignedGrantActivated`, `NonceInvalidated`.

## 6. Results (summary — details in `docs/RESULTS.md`)

| Metric | Result |
|---|---|
| Foundry tests | **76 / 76 pass** (45 unit, 15 signed-grant, 5 security, 6 fuzz × 256 runs, 5 invariants × 256 runs × depth 100) |
| Invariant campaign | 25,600 random calls, 564 successful payments, 0 violations |
| Mutation testing | **17 / 17** injected bugs detected |
| Planner tests (pytest) | 8 / 8 pass |
| `payMerchant` gas | 88,613 (repeat merchant) – 122,825 (first payment) vs 34,150–51,250 for a raw ERC-20 transfer |
| `grantPermissions` gas | ≈ 117k + ≈ 47k per merchant (replacing grant) |
| `revokePermissions` gas | 29,911 |

## 7. Design decisions and limits

* One current grant; a new grant gets a new id, so old allowlists and request ids never carry over and a revoked grant can never be revived.
* Checks-effects-interactions + `nonReentrant` + `SafeERC20`; failed transfers revert the whole payment (no budget or id lost).
* Allowlist capped at 20 merchants to bound grant gas.
* The vault constrains *payments*, not product quality, prices, delivery or merchant honesty.
  Payment metadata is public on-chain. Revocation cannot undo payments mined earlier.
* Local prototype, not audited. Mock tokens and Anvil test keys only.

## 8. Team responsibilities

| Member | Ownership |
|---|---|
| Pradnya Sanjeev Nidagundi | Vault contracts, RBAC, EIP-712 signed grants |
| Mahima Ramdas Bhat | Python agent, planner, merchant simulator + verification |
| Yash Ravindra Charde | React dashboard, wallet/Anvil integration |
| Sahana Jayasimha Holkal | Adversarial tests, fuzz/invariants, mutation testing, gas benchmarks |

## 9. References

ERC-20 (EIP-20) · EIP-712 typed structured data signing · ERC-3009 transfer with authorization ·
OpenZeppelin Contracts 4.9 · Foundry Book · Solidity 0.8.12 docs.
