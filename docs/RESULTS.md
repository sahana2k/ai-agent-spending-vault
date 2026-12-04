# Evaluation Results

Compiler: solc 0.8.12 (optimizer, 200 runs) · OpenZeppelin 4.9.6 · forge-std 1.9.4.
Gas = full transaction `gasUsed` (incl. 21,000 intrinsic, calldata, cold/warm access, refunds) under the Cancun/Prague schedule used by current Anvil.
Reproduce with `forge test`, `forge test --gas-report` and the scripts in `agent/`.

## 1. Test suites

| Suite | Focus | Passed |
|---|---|---|
| `AgentSpendingVaultTest` | unit: funding, grants, every payment rule, revocation, withdrawal, views, demo flow | 45/45 |
| `SignedGrantTest` | EIP-712: digest, relay, replay, cancel, deadline, tamper, wrong signer/chain/vault | 15/15 |
| `SecurityTest` | re-entrancy through token hook, false-returning token atomicity | 5/5 |
| `FuzzTest` | 6 property fuzz tests × 256 runs | 6/6 |
| `InvariantTest` | 5 stateful invariants, 256 runs × depth 100 | 5/5 |
| **Total** | | **76/76** |

Planner unit tests (`pytest agent/tests`): 8/8 pass.

### Invariants (all held)

- `invariant_BudgetAccounting (runs: 256, calls: 25600, reverts: 0, successful payments: 564)`
- `invariant_NoPaymentAfterRevokeOrExpiry (runs: 256, calls: 25600, reverts: 0, successful payments: 564)`
- `invariant_OnlyApprovedMerchantsReceiveFunds (runs: 256, calls: 25600, reverts: 0, successful payments: 564)`
- `invariant_SpentNeverExceedsBudget (runs: 256, calls: 25600, reverts: 0, successful payments: 564)`
- `invariant_TokenConservation (runs: 256, calls: 25600, reverts: 0, successful payments: 564)`

## 2. Mutation testing

Each mutant injects one bug into `AgentSpendingVault.sol`; the full suite is re-run.

| Mutant | Detected | Example killing tests |
|---|---|---|
| M1 caller check removed | yes | `test_NewGrant_ReplacesAgent`, `test_Pay_RevertsBeforeAnyGrant` |
| M2 revocation check removed | yes | `test_Demo_CompleteShoppingWorkflow`, `test_Revoke_BlocksLaterPaymentsAndEmits` |
| M3 expiry off-by-one (>= to >) | yes | `test_Pay_RevertsAtExactExpiry`, `testFuzz_AnyTimeAtOrAfterExpiryReverts` |
| M4 merchant allowlist check removed | yes | `test_Demo_CompleteShoppingWorkflow`, `test_NewGrant_DoesNotInheritOldAllowlist` |
| M5 replay check removed | yes | `test_Demo_CompleteShoppingWorkflow`, `test_Pay_DuplicateIdRevertsEvenForDifferentMerchantOrAmount` |
| M6 per-payment cap removed | yes | `test_Demo_CompleteShoppingWorkflow`, `test_Pay_RevertsOverPerPaymentLimit` |
| M7 cumulative budget check removed | yes | `test_Pay_RevertsWhenCumulativeBudgetExceeded` |
| M8 budget not decremented | yes | `test_Demo_CompleteShoppingWorkflow`, `test_Pay_ExactlyPerPaymentLimitSucceeds` |
| M9 nonReentrant removed from payMerchant | yes | `test_Reentrancy_PayMerchantCannotBeReentered` |
| M10 onlyOwner removed from withdraw | yes | `test_Withdraw_RevertsForAgentAndStranger`, `test_Reentrancy_WithdrawFromHookBlockedByAccessControl` |
| M11 signed-grant nonce not consumed | yes | `test_Signed_RelayerActivatesOwnerSignedGrant`, `test_Signed_ReusedSignatureReverts` |
| M12 signer not checked | yes | `test_Signed_NonOwnerSignatureReverts`, `test_Signed_TamperedBudgetReverts` |
| M13 grant id not incremented (state leaks across grants) | yes | `test_Grant_DeduplicatesMerchants`, `test_Grant_StoresPolicyAndEmits` |
| M14 zero request id allowed | yes | `test_Pay_RevertsOnZeroRequestId` |
| M15 revoke does not set flag | yes | `test_Demo_CompleteShoppingWorkflow`, `test_Revoke_BlocksLaterPaymentsAndEmits` |
| M16 signature deadline ignored | yes | `test_Signed_ExpiredDeadlineReverts` |
| M17 vault-balance check removed from payMerchant | yes | `test_Pay_RevertsWithInsufficientBalanceWithoutConsumingId` |

**Mutation score: 17/17.**

## 3. Gas (transaction gasUsed)

| Operation | gasUsed | Result |
|---|---:|---|
| Deploy MockToken | 616,345 | success |
| Deploy AgentSpendingVault | 2,004,706 | success |
| Baseline: ERC-20 transfer (new recipient) | 51,250 | success |
| Baseline: ERC-20 transfer (existing recipient) | 34,150 | success |
| ERC-20 approve (owner -> vault) | 46,568 | success |
| fund(100 SHOP) - first deposit | 61,903 | success |
| fund(50 SHOP) - top-up | 44,803 | success |
| grantPermissions - 3 merchants (first grant) | 322,746 | success |
| payMerchant - first payment to a merchant | 122,825 | success |
| payMerchant - repeat merchant | 88,613 | success |
| payMerchant - second merchant | 105,725 | success |
| Rejected: unapproved merchant | 36,095 | reverted |
| Rejected: over per-payment cap | 40,741 | reverted |
| Rejected: duplicate request id | 38,604 | reverted |
| Rejected: non-agent caller | 31,571 | reverted |
| revokePermissions | 29,911 | success |
| Rejected: payment after revoke | 33,874 | reverted |
| withdrawUnused (partial) | 43,197 | success |
| grantPermissions - 1 merchant (replacing grant) | 117,134 | success |
| grantPermissions - 3 merchants (replacing grant) | 206,146 | success |
| grantPermissions - 10 merchants (replacing grant) | 535,764 | success |
| grantPermissions - 20 merchants (replacing grant) | 1,006,664 | success |
| invalidateNonce | 45,059 | success |
| activateSignedGrant - 3 merchants (relayer pays gas) | 246,381 | success |
| Rejected: replayed signed grant | 31,440 | reverted |
| payMerchant - last 20 SHOP (budget 60, cap 20) | 122,789 | success |

Observations:

- A policy-checked payment costs 1.7–2.6× a bare ERC-20 transfer: the extra ~50–70k gas buys 9 on-chain checks, a replay-protection write and an audit event.
- Grant cost is linear in allowlist size (≈47k gas per merchant on a replacing grant: allowlist mapping + display array + event), hence `MAX_MERCHANTS = 20`.
- Rejected attacks are cheap (31–41k) and are paid by the attacker's gas, never by the user's token budget.
- `paymentCount` and the stored merchant array are convenience state (≈5–22k and ≈22k gas); events alone could replace them in a gas-optimised build.
