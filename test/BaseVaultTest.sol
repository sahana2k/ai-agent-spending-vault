// SPDX-License-Identifier: MIT
pragma solidity 0.8.12;

import "forge-std/Test.sol";
import "../contracts/AgentSpendingVault.sol";
import "../contracts/MockToken.sol";

/// @notice Shared fixture: the proposal's grocery scenario.
///         Owner funds 100 SHOP, grants the agent a 100 SHOP budget with a
///         30 SHOP per-purchase cap, 3 approved stores, valid for 1 day.
abstract contract BaseVaultTest is Test {
    MockToken internal token;
    AgentSpendingVault internal vault;

    // The owner is a key we control so signed-grant tests can sign as the owner.
    uint256 internal constant OWNER_PK = 0xA11CE0;
    address internal owner;

    address internal agent = makeAddr("agent");
    address internal freshMart = makeAddr("freshMart");
    address internal greenGrocer = makeAddr("greenGrocer");
    address internal cornerStore = makeAddr("cornerStore");
    address internal attacker = makeAddr("attacker");
    address internal unknownShop = makeAddr("unknownShop");

    uint256 internal constant BUDGET = 100 ether;
    uint256 internal constant LIMIT = 30 ether;
    uint64 internal expiry;

    function setUp() public virtual {
        owner = vm.addr(OWNER_PK);
        vm.startPrank(owner);
        token = new MockToken();
        vault = new AgentSpendingVault(address(token));
        token.approve(address(vault), type(uint256).max);
        vault.fund(BUDGET);
        expiry = uint64(block.timestamp + 1 days);
        vault.grantPermissions(agent, _stores(), BUDGET, LIMIT, expiry);
        vm.stopPrank();
    }

    function _stores() internal view returns (address[] memory m) {
        m = new address[](3);
        m[0] = freshMart;
        m[1] = greenGrocer;
        m[2] = cornerStore;
    }

    function _one(address a) internal pure returns (address[] memory m) {
        m = new address[](1);
        m[0] = a;
    }

    function _pay(address merchant, uint256 amount, bytes32 id) internal {
        vm.prank(agent);
        vault.payMerchant(merchant, amount, id);
    }

    function _remaining() internal view returns (uint256) {
        return vault.getCurrentGrant().remainingBudget;
    }
}
