// SPDX-License-Identifier: MIT
pragma solidity 0.8.12;

import "./BaseVaultTest.sol";

/// @notice Fuzz tests: random amounts, merchants and callers against the policy.
contract FuzzTest is BaseVaultTest {
    function testFuzz_PaymentWithinLimitsSucceeds(uint256 amount, uint8 storeIdx) public {
        amount = bound(amount, 1, LIMIT);
        address m = _stores()[storeIdx % 3];
        _pay(m, amount, keccak256(abi.encode(amount, storeIdx)));
        assertEq(_remaining(), BUDGET - amount);
        assertEq(token.balanceOf(m), amount);
    }

    function testFuzz_OverLimitAlwaysReverts(uint256 amount) public {
        amount = bound(amount, LIMIT + 1, type(uint256).max);
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.PaymentLimitExceeded.selector);
        vault.payMerchant(freshMart, amount, bytes32("fuzz"));
    }

    function testFuzz_NonAgentAlwaysReverts(address caller, uint256 amount) public {
        vm.assume(caller != agent);
        amount = bound(amount, 1, LIMIT);
        vm.prank(caller);
        vm.expectRevert(IAgentSpendingVault.NotAgent.selector);
        vault.payMerchant(freshMart, amount, bytes32("fuzz"));
    }

    function testFuzz_UnapprovedMerchantAlwaysReverts(address merchant) public {
        vm.assume(merchant != freshMart && merchant != greenGrocer && merchant != cornerStore);
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.MerchantNotApproved.selector);
        vault.payMerchant(merchant, 1 ether, bytes32("fuzz"));
    }

    function testFuzz_AnyTimeAtOrAfterExpiryReverts(uint256 t) public {
        t = bound(t, expiry, type(uint64).max);
        vm.warp(t);
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.GrantExpired.selector);
        vault.payMerchant(freshMart, 1 ether, bytes32("fuzz"));
    }

    /// @notice Random purchase sequence: whatever the agent tries, total spent <= budget.
    function testFuzz_RandomSequenceNeverExceedsBudget(uint256[12] memory amounts) public {
        uint256 spent;
        for (uint256 i = 0; i < amounts.length; i++) {
            uint256 a = bound(amounts[i], 1, LIMIT);
            vm.prank(agent);
            try vault.payMerchant(_stores()[i % 3], a, bytes32(i + 1)) {
                spent += a;
            } catch {}
        }
        assertLe(spent, BUDGET);
        assertEq(spent + _remaining(), BUDGET);
        assertEq(vault.getVaultBalance(), BUDGET - spent);
    }
}

/// @notice Handler that the invariant fuzzer drives with random call sequences,
///         including hostile ones (unknown merchants, replays, over-limit amounts,
///         time jumps, revocations and owner withdrawals).
contract VaultHandler is Test {
    AgentSpendingVault public vault;
    MockToken public token;
    address public owner;
    address public agent;
    address[] public merchants;
    address public outsider;

    uint256 public ghostPaid;          // sum of successful payments
    uint256 public ghostPayments;      // number of successful payments
    uint256 public ghostPaidAfterRevoke;
    uint256 public ghostPaidAfterExpiry;
    bool public revoked;
    uint256 public calls;

    constructor(AgentSpendingVault v, MockToken t, address o, address a, address[] memory m) {
        vault = v;
        token = t;
        owner = o;
        agent = a;
        merchants = m;
        outsider = makeAddr("outsider");
    }

    function pay(uint256 merchantSeed, uint256 amount, uint256 idSeed) external {
        calls++;
        // 1 in 4 attempts targets an unapproved address.
        address m = merchantSeed % 4 == 3 ? outsider : merchants[merchantSeed % 3];
        amount = bound(amount, 0, 60 ether); // includes zero and over-limit values
        bytes32 id = bytes32(idSeed % 16);   // small id space forces replays
        bool wasRevoked = revoked;
        bool wasExpired = block.timestamp >= vault.getCurrentGrant().expiresAt;
        vm.prank(agent);
        try vault.payMerchant(m, amount, id) {
            ghostPaid += amount;
            ghostPayments++;
            if (wasRevoked) ghostPaidAfterRevoke += amount;
            if (wasExpired) ghostPaidAfterExpiry += amount;
        } catch {}
    }

    function warp(uint256 secs) external {
        calls++;
        vm.warp(block.timestamp + bound(secs, 0, 2 hours));
    }

    /// @dev Revokes with ~10% probability so most sequences also exercise payments.
    function revoke(uint256 seed) external {
        calls++;
        if (revoked || seed % 10 != 0) return;
        vm.prank(owner);
        vault.revokePermissions();
        revoked = true;
    }

    function withdraw(uint256 amount) external {
        calls++;
        uint256 bal = vault.getVaultBalance();
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        vm.prank(owner);
        vault.withdrawUnused(amount);
    }

    function merchantBalances() external view returns (uint256 s) {
        for (uint256 i = 0; i < merchants.length; i++) s += token.balanceOf(merchants[i]);
    }
}

/// @notice Stateful invariants required by the proposal's evaluation plan.
contract InvariantTest is BaseVaultTest {
    VaultHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new VaultHandler(vault, token, owner, agent, _stores());
        targetContract(address(handler));
    }

    /// Cumulative spending never exceeds the authorized budget.
    function invariant_SpentNeverExceedsBudget() public view {
        assertLe(handler.ghostPaid(), BUDGET);
        assertEq(vault.totalSpent(), handler.ghostPaid());
    }

    /// Remaining budget accounting is exact.
    function invariant_BudgetAccounting() public view {
        IAgentSpendingVault.Grant memory g = vault.getCurrentGrant();
        assertEq(g.remainingBudget + handler.ghostPaid(), g.budget);
    }

    /// Money only goes to approved merchants; the outsider and the agent never get paid.
    function invariant_OnlyApprovedMerchantsReceiveFunds() public view {
        assertEq(token.balanceOf(handler.outsider()), 0);
        assertEq(token.balanceOf(agent), 0);
        assertEq(handler.merchantBalances(), handler.ghostPaid());
    }

    /// No payment succeeds after revocation or at/after expiry.
    function invariant_NoPaymentAfterRevokeOrExpiry() public view {
        assertEq(handler.ghostPaidAfterRevoke(), 0);
        assertEq(handler.ghostPaidAfterExpiry(), 0);
    }

    /// Token conservation: vault + merchants + owner withdrawals == funded amount.
    function invariant_TokenConservation() public view {
        uint256 ownerGain = token.balanceOf(owner) - (token.totalSupply() - BUDGET);
        assertEq(vault.getVaultBalance() + handler.merchantBalances() + ownerGain, BUDGET);
    }
}
