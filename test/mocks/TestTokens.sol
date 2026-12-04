// SPDX-License-Identifier: MIT
pragma solidity 0.8.12;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "../../contracts/interfaces/IAgentSpendingVault.sol";

/// @notice Receiver hook used by HookToken (ERC-777-like callback on transfer).
interface ITokenReceiver {
    function onTokenReceived(address from, uint256 amount) external;
}

/// @notice Test-only token that calls the recipient back on every transfer.
///         Used to prove the vault's nonReentrant + checks-effects-interactions.
contract HookToken is ERC20 {
    /// @dev Only registered recipients get the callback (so funding the vault works).
    mapping(address => bool) public hooked;

    constructor() ERC20("Hook Token", "HOOK") {
        _mint(msg.sender, 1_000_000 ether);
    }

    function setHooked(address who, bool on) external {
        hooked[who] = on;
    }

    function _afterTokenTransfer(address from, address to, uint256 amount) internal override {
        if (from != address(0) && hooked[to]) {
            ITokenReceiver(to).onTokenReceived(from, amount);
        }
    }
}

/// @notice Malicious merchant: when paid, it immediately tries to pull more money
///         from the vault by re-entering payMerchant (and withdrawUnused).
contract ReentrantMerchant is ITokenReceiver {
    IAgentSpendingVault public immutable vault;
    uint8 public mode; // 0 = idle, 1 = re-enter payMerchant, 2 = re-enter withdrawUnused

    constructor(IAgentSpendingVault v) {
        vault = v;
    }

    function setMode(uint8 m) external {
        mode = m;
    }

    function onTokenReceived(address, uint256 amount) external override {
        if (mode == 1) {
            vault.payMerchant(address(this), amount, bytes32("reenter"));
        } else if (mode == 2) {
            vault.withdrawUnused(amount);
        }
    }
}

/// @notice Test-only token whose transfer() returns false instead of reverting
///         once `failTransfers` is switched on. SafeERC20 must turn that into a revert.
contract FalseReturnToken is ERC20 {
    bool public failTransfers;

    constructor() ERC20("False Token", "FALSE") {
        _mint(msg.sender, 1_000_000 ether);
    }

    function setFail(bool f) external {
        failTransfers = f;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (failTransfers) return false;
        return super.transfer(to, amount);
    }
}
