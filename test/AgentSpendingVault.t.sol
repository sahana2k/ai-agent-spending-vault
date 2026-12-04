// SPDX-License-Identifier: MIT
pragma solidity 0.8.12;

import "./BaseVaultTest.sol";

/// @notice Unit tests for funding, grants, payments, revocation, withdrawal and views.
///         Each policy rule has at least one positive and one negative case.
contract AgentSpendingVaultTest is BaseVaultTest {
    // Re-declared so vm.expectEmit can match them.
    event VaultFunded(address indexed owner, uint256 amount);
    event PermissionsGranted(uint256 indexed grantId, address indexed agent, uint256 budget, uint256 perPaymentLimit, uint64 expiresAt);
    event MerchantApproved(uint256 indexed grantId, address indexed merchant);
    event PaymentExecuted(uint256 indexed grantId, bytes32 indexed requestId, address indexed merchant, uint256 amount);
    event PermissionsRevoked(uint256 indexed grantId);
    event TokensWithdrawn(address indexed owner, uint256 amount);

    // ================================================================
    // Deployment
    // ================================================================

    function test_Constructor_SetsOwnerAndToken() public view {
        assertEq(vault.owner(), owner);
        assertEq(address(vault.token()), address(token));
        assertEq(vault.currentGrantId(), 1);
    }

    function test_Constructor_RevertsOnZeroToken() public {
        vm.expectRevert(IAgentSpendingVault.InvalidAddress.selector);
        new AgentSpendingVault(address(0));
    }

    // ================================================================
    // Funding & withdrawal (owner only)
    // ================================================================

    function test_Fund_IncreasesBalanceAndEmits() public {
        vm.expectEmit(true, false, false, true, address(vault));
        emit VaultFunded(owner, 50 ether);
        vm.prank(owner);
        vault.fund(50 ether);
        assertEq(vault.getVaultBalance(), 150 ether);
    }

    function test_Fund_RevertsOnZero() public {
        vm.prank(owner);
        vm.expectRevert(IAgentSpendingVault.InvalidAmount.selector);
        vault.fund(0);
    }

    function test_Fund_RevertsForNonOwner() public {
        vm.prank(attacker);
        vm.expectRevert(IAgentSpendingVault.NotOwner.selector);
        vault.fund(1 ether);
    }

    function test_Withdraw_ReturnsTokensToOwner() public {
        uint256 before = token.balanceOf(owner);
        vm.expectEmit(true, false, false, true, address(vault));
        emit TokensWithdrawn(owner, 40 ether);
        vm.prank(owner);
        vault.withdrawUnused(40 ether);
        assertEq(token.balanceOf(owner), before + 40 ether);
        assertEq(vault.getVaultBalance(), 60 ether);
    }

    function test_Withdraw_RevertsOnZeroOrTooMuch() public {
        vm.startPrank(owner);
        vm.expectRevert(IAgentSpendingVault.InvalidAmount.selector);
        vault.withdrawUnused(0);
        vm.expectRevert(IAgentSpendingVault.InsufficientVaultBalance.selector);
        vault.withdrawUnused(101 ether);
        vm.stopPrank();
    }

    function test_Withdraw_RevertsForAgentAndStranger() public {
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.NotOwner.selector);
        vault.withdrawUnused(1 ether);
        vm.prank(attacker);
        vm.expectRevert(IAgentSpendingVault.NotOwner.selector);
        vault.withdrawUnused(1 ether);
    }

    // ================================================================
    // Grant creation & validation
    // ================================================================

    function test_Grant_StoresPolicyAndEmits() public {
        uint64 exp = uint64(block.timestamp + 2 hours);
        vm.expectEmit(true, true, false, false, address(vault));
        emit MerchantApproved(2, freshMart);
        vm.expectEmit(true, true, false, true, address(vault));
        emit PermissionsGranted(2, agent, 50 ether, 10 ether, exp);
        vm.prank(owner);
        vault.grantPermissions(agent, _one(freshMart), 50 ether, 10 ether, exp);

        IAgentSpendingVault.Grant memory g = vault.getCurrentGrant();
        assertEq(g.agent, agent);
        assertEq(g.budget, 50 ether);
        assertEq(g.remainingBudget, 50 ether);
        assertEq(g.perPaymentLimit, 10 ether);
        assertEq(g.expiresAt, exp);
        assertTrue(g.active);
        assertFalse(g.revoked);
        assertEq(vault.currentGrantId(), 2);
        assertEq(vault.getMerchants().length, 1);
    }

    function test_Grant_RevertsForNonOwner() public {
        vm.prank(agent); // the agent cannot widen its own permissions
        vm.expectRevert(IAgentSpendingVault.NotOwner.selector);
        vault.grantPermissions(agent, _stores(), 1000 ether, 1000 ether, expiry);
    }

    function test_Grant_RevertsOnZeroAgent() public {
        vm.prank(owner);
        vm.expectRevert(IAgentSpendingVault.InvalidAddress.selector);
        vault.grantPermissions(address(0), _stores(), BUDGET, LIMIT, expiry);
    }

    function test_Grant_RevertsOnEmptyMerchantList() public {
        vm.prank(owner);
        vm.expectRevert(IAgentSpendingVault.InvalidGrant.selector);
        vault.grantPermissions(agent, new address[](0), BUDGET, LIMIT, expiry);
    }

    function test_Grant_RevertsOnZeroBudgetOrLimit() public {
        vm.startPrank(owner);
        vm.expectRevert(IAgentSpendingVault.InvalidGrant.selector);
        vault.grantPermissions(agent, _stores(), 0, LIMIT, expiry);
        vm.expectRevert(IAgentSpendingVault.InvalidGrant.selector);
        vault.grantPermissions(agent, _stores(), BUDGET, 0, expiry);
        vm.stopPrank();
    }

    function test_Grant_RevertsWhenLimitAboveBudget() public {
        vm.prank(owner);
        vm.expectRevert(IAgentSpendingVault.InvalidGrant.selector);
        vault.grantPermissions(agent, _stores(), 10 ether, 11 ether, expiry);
    }

    function test_Grant_RevertsOnPastOrCurrentExpiry() public {
        vm.prank(owner);
        vm.expectRevert(IAgentSpendingVault.InvalidGrant.selector);
        vault.grantPermissions(agent, _stores(), BUDGET, LIMIT, uint64(block.timestamp));
    }

    function test_Grant_RevertsOnZeroOrSelfMerchant() public {
        vm.startPrank(owner);
        vm.expectRevert(IAgentSpendingVault.InvalidAddress.selector);
        vault.grantPermissions(agent, _one(address(0)), BUDGET, LIMIT, expiry);
        vm.expectRevert(IAgentSpendingVault.InvalidAddress.selector);
        vault.grantPermissions(agent, _one(address(vault)), BUDGET, LIMIT, expiry);
        vm.stopPrank();
    }

    function test_Grant_RevertsOnTooManyMerchants() public {
        address[] memory many = new address[](21);
        for (uint256 i = 0; i < 21; i++) many[i] = address(uint160(0x1000 + i));
        vm.prank(owner);
        vm.expectRevert(IAgentSpendingVault.TooManyMerchants.selector);
        vault.grantPermissions(agent, many, BUDGET, LIMIT, expiry);
    }

    function test_Grant_DeduplicatesMerchants() public {
        address[] memory dup = new address[](3);
        dup[0] = freshMart;
        dup[1] = freshMart;
        dup[2] = greenGrocer;
        vm.prank(owner);
        vault.grantPermissions(agent, dup, BUDGET, LIMIT, expiry);
        assertEq(vault.getMerchants().length, 2);
    }

    function test_NewGrant_DoesNotInheritOldAllowlist() public {
        vm.prank(owner);
        vault.grantPermissions(agent, _one(greenGrocer), 20 ether, 10 ether, expiry);
        assertFalse(vault.isMerchantApproved(freshMart));
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.MerchantNotApproved.selector);
        vault.payMerchant(freshMart, 5 ether, bytes32("new-grant-1"));
    }

    function test_NewGrant_ResetsReplayScope() public {
        _pay(freshMart, 5 ether, bytes32("order-1"));
        vm.prank(owner);
        vault.grantPermissions(agent, _stores(), BUDGET, LIMIT, expiry);
        // Request IDs are unique per grant by design.
        _pay(freshMart, 5 ether, bytes32("order-1"));
        assertEq(token.balanceOf(freshMart), 10 ether);
    }

    function test_NewGrant_ReplacesAgent() public {
        address newAgent = makeAddr("newAgent");
        vm.prank(owner);
        vault.grantPermissions(newAgent, _stores(), BUDGET, LIMIT, expiry);
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.NotAgent.selector);
        vault.payMerchant(freshMart, 1 ether, bytes32("old-agent"));
    }

    // ================================================================
    // Payments: positive paths
    // ================================================================

    function test_Pay_ValidPaymentMovesTokensAndUpdatesBudget() public {
        vm.expectEmit(true, true, true, true, address(vault));
        emit PaymentExecuted(1, bytes32("purchase-1"), freshMart, 25 ether);
        _pay(freshMart, 25 ether, bytes32("purchase-1"));

        assertEq(token.balanceOf(freshMart), 25 ether);
        assertEq(_remaining(), 75 ether);
        assertEq(vault.totalSpent(), 25 ether);
        assertEq(vault.paymentCount(1), 1);
        assertTrue(vault.usedRequestId(1, bytes32("purchase-1")));
    }

    function test_Pay_ExactlyPerPaymentLimitSucceeds() public {
        _pay(freshMart, LIMIT, bytes32("edge-limit"));
        assertEq(_remaining(), BUDGET - LIMIT);
    }

    function test_Pay_ExactlyRemainingBudgetSucceeds() public {
        _pay(freshMart, 30 ether, bytes32("a"));
        _pay(greenGrocer, 30 ether, bytes32("b"));
        _pay(cornerStore, 30 ether, bytes32("c"));
        _pay(freshMart, 10 ether, bytes32("d")); // exactly the last 10
        assertEq(_remaining(), 0);
        assertEq(vault.getVaultBalance(), 0);
    }

    function test_Pay_LastSecondBeforeExpirySucceeds() public {
        vm.warp(expiry - 1);
        _pay(freshMart, 1 ether, bytes32("last-second"));
    }

    // ================================================================
    // Payments: every rejection reason
    // ================================================================

    function test_Pay_RevertsForUnauthorizedCaller() public {
        vm.prank(attacker);
        vm.expectRevert(IAgentSpendingVault.NotAgent.selector);
        vault.payMerchant(freshMart, 10 ether, bytes32("x"));
    }

    function test_Pay_RevertsForOwnerWhoIsNotAgent() public {
        vm.prank(owner);
        vm.expectRevert(IAgentSpendingVault.NotAgent.selector);
        vault.payMerchant(freshMart, 10 ether, bytes32("x"));
    }

    function test_Pay_RevertsForUnapprovedMerchant() public {
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.MerchantNotApproved.selector);
        vault.payMerchant(unknownShop, 10 ether, bytes32("x"));
    }

    function test_Pay_RevertsWhenAgentPaysItself() public {
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.MerchantNotApproved.selector);
        vault.payMerchant(agent, 10 ether, bytes32("self"));
    }

    function test_Pay_RevertsOverPerPaymentLimit() public {
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.PaymentLimitExceeded.selector);
        vault.payMerchant(freshMart, LIMIT + 1, bytes32("x"));
    }

    function test_Pay_RevertsOnZeroAmount() public {
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.InvalidAmount.selector);
        vault.payMerchant(freshMart, 0, bytes32("x"));
    }

    function test_Pay_RevertsOnZeroRequestId() public {
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.RequestIdRequired.selector);
        vault.payMerchant(freshMart, 1 ether, bytes32(0));
    }

    function test_Pay_RevertsWhenCumulativeBudgetExceeded() public {
        _pay(freshMart, 30 ether, bytes32("5a"));
        _pay(greenGrocer, 30 ether, bytes32("5b"));
        _pay(cornerStore, 30 ether, bytes32("5c"));
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.BudgetExceeded.selector);
        vault.payMerchant(freshMart, 20 ether, bytes32("5d"));
        assertEq(_remaining(), 10 ether);
    }

    function test_Pay_RevertsAtExactExpiry() public {
        vm.warp(expiry);
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.GrantExpired.selector);
        vault.payMerchant(freshMart, 1 ether, bytes32("x"));
    }

    function test_Pay_RevertsAfterExpiry() public {
        vm.warp(block.timestamp + 2 days);
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.GrantExpired.selector);
        vault.payMerchant(freshMart, 10 ether, bytes32("x"));
        assertFalse(vault.isPermissionActive());
    }

    function test_Pay_RevertsOnDuplicateRequestId() public {
        _pay(freshMart, 10 ether, bytes32("purchase-8"));
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.DuplicateRequest.selector);
        vault.payMerchant(freshMart, 10 ether, bytes32("purchase-8"));
    }

    function test_Pay_DuplicateIdRevertsEvenForDifferentMerchantOrAmount() public {
        _pay(freshMart, 10 ether, bytes32("order-42"));
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.DuplicateRequest.selector);
        vault.payMerchant(greenGrocer, 3 ether, bytes32("order-42"));
    }

    function test_Pay_RevertsWithInsufficientBalanceWithoutConsumingId() public {
        vm.prank(owner);
        vault.withdrawUnused(90 ether);
        bytes32 id = bytes32("purchase-9");

        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.InsufficientVaultBalance.selector);
        vault.payMerchant(freshMart, 20 ether, id);
        assertFalse(vault.usedRequestId(1, id));
        assertEq(_remaining(), BUDGET);

        // Top up and retry with the SAME request id.
        vm.prank(owner);
        vault.fund(20 ether);
        _pay(freshMart, 20 ether, id);
        assertTrue(vault.usedRequestId(1, id));
    }

    function test_Pay_RevertsBeforeAnyGrant() public {
        vm.startPrank(owner);
        AgentSpendingVault fresh = new AgentSpendingVault(address(token));
        vm.stopPrank();
        // No grant: agent slot is address(0), so every caller is rejected.
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.NotAgent.selector);
        fresh.payMerchant(freshMart, 1 ether, bytes32("x"));
        assertFalse(fresh.isPermissionActive());
    }

    // ================================================================
    // Revocation
    // ================================================================

    function test_Revoke_BlocksLaterPaymentsAndEmits() public {
        vm.expectEmit(true, false, false, false, address(vault));
        emit PermissionsRevoked(1);
        vm.prank(owner);
        vault.revokePermissions();

        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.GrantInactive.selector);
        vault.payMerchant(freshMart, 10 ether, bytes32("x"));
        assertFalse(vault.isPermissionActive());
    }

    function test_Revoke_DoesNotUndoEarlierPayments() public {
        _pay(freshMart, 20 ether, bytes32("before"));
        vm.prank(owner);
        vault.revokePermissions();
        assertEq(token.balanceOf(freshMart), 20 ether);
        assertEq(vault.getVaultBalance(), 80 ether);
    }

    function test_Revoke_RevertsTwiceAndForNonOwner() public {
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.NotOwner.selector);
        vault.revokePermissions();

        vm.startPrank(owner);
        vault.revokePermissions();
        vm.expectRevert(IAgentSpendingVault.GrantInactive.selector);
        vault.revokePermissions();
        vm.stopPrank();
    }

    function test_Revoke_NewGrantRestoresServiceWithFreshBudget() public {
        _pay(freshMart, 30 ether, bytes32("a"));
        vm.startPrank(owner);
        vault.revokePermissions();
        vault.grantPermissions(agent, _stores(), 40 ether, 20 ether, expiry);
        vm.stopPrank();
        _pay(freshMart, 20 ether, bytes32("b"));
        assertEq(_remaining(), 20 ether);
        assertEq(vault.currentGrantId(), 2);
    }

    // ================================================================
    // Views
    // ================================================================

    function test_Views_ReportCurrentState() public view {
        assertTrue(vault.isPermissionActive());
        assertTrue(vault.isMerchantApproved(cornerStore));
        assertFalse(vault.isMerchantApproved(unknownShop));
        address[] memory m = vault.getMerchants();
        assertEq(m.length, 3);
        assertEq(m[0], freshMart);
        assertEq(vault.getVaultBalance(), BUDGET);
        assertEq(vault.totalSpent(), 0);
    }

    // ================================================================
    // End-to-end demo flow (mirrors the live presentation)
    // ================================================================

    function test_Demo_CompleteShoppingWorkflow() public {
        emit log_string("STEP 1: owner funded 100 SHOP and granted 100/30 to agent");
        // Step 2: valid purchases at two different stores.
        _pay(freshMart, 25 ether, bytes32("order-1"));
        _pay(greenGrocer, 18 ether, bytes32("order-2"));
        assertEq(_remaining(), 57 ether);
        emit log_named_uint("Remaining budget after 2 orders", _remaining() / 1 ether);

        // Step 3: compromised agent tries to drain: over-limit, unknown shop, replay.
        vm.startPrank(agent);
        vm.expectRevert(IAgentSpendingVault.PaymentLimitExceeded.selector);
        vault.payMerchant(freshMart, 40 ether, bytes32("attack-1"));
        vm.expectRevert(IAgentSpendingVault.MerchantNotApproved.selector);
        vault.payMerchant(attacker, 10 ether, bytes32("attack-2"));
        vm.expectRevert(IAgentSpendingVault.DuplicateRequest.selector);
        vault.payMerchant(freshMart, 25 ether, bytes32("order-1"));
        vm.stopPrank();
        emit log_string("STEP 3: three attack payments rejected");

        // Step 4: owner revokes; nothing else moves.
        vm.prank(owner);
        vault.revokePermissions();
        vm.prank(agent);
        vm.expectRevert(IAgentSpendingVault.GrantInactive.selector);
        vault.payMerchant(cornerStore, 5 ether, bytes32("order-3"));

        // Step 5: owner recovers the unspent balance.
        vm.prank(owner);
        vault.withdrawUnused(57 ether);
        assertEq(vault.getVaultBalance(), 0);
        assertEq(token.balanceOf(freshMart) + token.balanceOf(greenGrocer), 43 ether);
        assertEq(token.balanceOf(attacker), 0);
        emit log_string("DEMO COMPLETE: all restrictions enforced");
    }
}
