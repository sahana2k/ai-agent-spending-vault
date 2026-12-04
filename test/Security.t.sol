// SPDX-License-Identifier: MIT
pragma solidity 0.8.12;

import "forge-std/Test.sol";
import "../contracts/AgentSpendingVault.sol";
import "./mocks/TestTokens.sol";

/// @notice Adversarial tests that need special tokens: re-entrancy through a
///         transfer hook, and a token that returns `false` instead of reverting.
contract SecurityTest is Test {
    address internal owner = makeAddr("owner");
    address internal agent = makeAddr("agent");
    address internal honestShop = makeAddr("honestShop");

    function _grant(AgentSpendingVault v, address m1, address m2) internal {
        address[] memory m = new address[](2);
        m[0] = m1;
        m[1] = m2;
        vm.prank(owner);
        v.grantPermissions(agent, m, 100 ether, 30 ether, uint64(block.timestamp + 1 days));
    }

    // ---------------- Re-entrancy ----------------

    function _hookSetup() internal returns (HookToken t, AgentSpendingVault v, ReentrantMerchant evil) {
        vm.startPrank(owner);
        t = new HookToken();
        v = new AgentSpendingVault(address(t));
        t.approve(address(v), 100 ether);
        v.fund(100 ether);
        vm.stopPrank();
        evil = new ReentrantMerchant(IAgentSpendingVault(address(v)));
        t.setHooked(address(evil), true);
        _grant(v, address(evil), honestShop);
    }

    function test_Reentrancy_PayMerchantCannotBeReentered() public {
        (HookToken t, AgentSpendingVault v, ReentrantMerchant evil) = _hookSetup();
        evil.setMode(1);
        vm.prank(agent);
        vm.expectRevert(bytes("ReentrancyGuard: reentrant call"));
        v.payMerchant(address(evil), 10 ether, bytes32("pay-evil"));

        // Whole payment rolled back: no tokens moved, budget and id untouched.
        assertEq(t.balanceOf(address(evil)), 0);
        assertEq(v.getCurrentGrant().remainingBudget, 100 ether);
        assertFalse(v.usedRequestId(1, bytes32("pay-evil")));
    }

    function test_Reentrancy_WithdrawFromHookBlockedByAccessControl() public {
        (, AgentSpendingVault v, ReentrantMerchant evil) = _hookSetup();
        evil.setMode(2);
        vm.prank(agent);
        // onlyOwner runs before nonReentrant, so the merchant is rejected as non-owner.
        vm.expectRevert(IAgentSpendingVault.NotOwner.selector);
        v.payMerchant(address(evil), 10 ether, bytes32("pay-evil-2"));
    }

    function test_Reentrancy_HonestHookMerchantStillPaid() public {
        (HookToken t, AgentSpendingVault v, ReentrantMerchant evil) = _hookSetup();
        evil.setMode(0); // hook does nothing
        vm.prank(agent);
        v.payMerchant(address(evil), 10 ether, bytes32("ok"));
        assertEq(t.balanceOf(address(evil)), 10 ether);
    }

    // ---------------- Failed transfers are atomic ----------------

    function test_FalseReturningTransfer_RevertsAtomically() public {
        vm.startPrank(owner);
        FalseReturnToken t = new FalseReturnToken();
        AgentSpendingVault v = new AgentSpendingVault(address(t));
        t.approve(address(v), 100 ether);
        v.fund(100 ether);
        vm.stopPrank();
        _grant(v, honestShop, makeAddr("shop2"));

        t.setFail(true);
        vm.prank(agent);
        vm.expectRevert(bytes("SafeERC20: ERC20 operation did not succeed"));
        v.payMerchant(honestShop, 10 ether, bytes32("will-fail"));

        assertEq(v.getCurrentGrant().remainingBudget, 100 ether);
        assertFalse(v.usedRequestId(1, bytes32("will-fail")));
        assertEq(v.paymentCount(1), 0);

        // Once the token works again the same request id can be paid.
        t.setFail(false);
        vm.prank(agent);
        v.payMerchant(honestShop, 10 ether, bytes32("will-fail"));
        assertEq(t.balanceOf(honestShop), 10 ether);
    }

    function test_FundWithoutApprovalReverts() public {
        vm.startPrank(owner);
        FalseReturnToken t = new FalseReturnToken();
        AgentSpendingVault v = new AgentSpendingVault(address(t));
        vm.expectRevert(bytes("ERC20: insufficient allowance"));
        v.fund(1 ether);
        vm.stopPrank();
    }
}
