# Adversarial Test Plan and Benchmarks

**Owner:** Sahana Jayasimha Holkal (with team review)

This plan covers the evaluation described in the group proposal. **Status: fully implemented** — see [`RESULTS.md`](RESULTS.md) for counts, pass rates, mutation score and gas.

## Positive test cases

- Owner deposits test tokens.
- Owner creates an active policy with permitted merchants.
- Authorized agent pays a permitted merchant within both limits.
- Payment emits a traceable event and reduces remaining grant budget.
- Owner revokes the grant and withdraws unused tokens.
- Owner issues a fresh grant without inheriting a previous grant's merchant allowlist.

## Negative / adversarial test cases

| Scenario | Expected result |
|---|---|
| Stranger calls `grantPermissions` or `withdrawUnused` | Revert; owner-only operation |
| Stranger calls `payMerchant` | Revert; unauthorized agent |
| Agent sends to unapproved merchant | Revert; restricted recipient |
| Agent requests zero or over-limit amount | Revert |
| Total purchases exceed grant budget | Revert |
| Agent pays after deadline | Revert |
| Agent pays after owner revokes grant | Revert |
| Same request ID reused in same grant | Revert |
| Vault has insufficient token balance | Revert with no request ID consumed |
| Owner grants with empty merchant list, zero budget, or invalid expiry | Revert |
| Old merchant from previous grant is used | Revert unless newly approved |

## Property/invariant tests (implemented in `test/Invariant.t.sol`)

- Sum of successful payments under each grant never exceeds its original budget.
- Remaining budget never increases during purchases.
- A failed payment never decreases remaining budget, consumes its ID, or changes merchant balances.
- No payment succeeds after revocation has been processed on-chain.
- No payment succeeds at or after the grant expiration.
- A grant cannot transfer tokens to an unapproved merchant.

## Gas benchmarks (results in `RESULTS.md`)

Record `gasUsed` for:
1. `grantPermissions` with 1 versus 3 merchants.
2. `payMerchant` using a small versus maximum permitted amount.
3. `revokePermissions`.
4. `withdrawUnused`.

Report compiler/version, test environment, number of cases, pass percentage, and min/mean/max gas. **Gas is an Ethereum execution cost, not part of the token spending budget.**

## Signed-grant tests (implemented in `test/SignedGrant.t.sol`)

Reused signature, revoked-then-replayed signature, owner cancellation, expired deadline,
non-owner signer, tampered merchant list / budget, wrong chain id (`vm.chainId`), signature for a
different vault, malformed signature, invalid grant parameters under a valid signature.

## Security tests (`test/Security.t.sol`)

Re-entrancy through an ERC-777-style hook token (malicious merchant re-enters `payMerchant` /
`withdrawUnused`), a token whose `transfer` returns `false` (SafeERC20 must revert atomically), and
funding without approval.

## Mutation testing

17 single-line bugs were injected into the vault (removed checks, off-by-one expiry, missing
nonce consumption, missing `nonReentrant`, etc.); all 17 were detected by the suite.
