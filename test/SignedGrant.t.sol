// SPDX-License-Identifier: MIT
pragma solidity 0.8.12;

import "./BaseVaultTest.sol";

/// @notice EIP-712 signed-delegation tests: valid activation, replay, cancellation,
///         expiry, tampering, wrong signer, wrong chain and wrong vault.
contract SignedGrantTest is BaseVaultTest {
    event SignedGrantActivated(uint256 indexed grantId, uint256 indexed nonce, address indexed submitter);
    event NonceInvalidated(uint256 indexed nonce);

    uint256 internal constant NONCE = 7;
    uint256 internal deadline;
    address internal relayer = makeAddr("relayer");

    function setUp() public override {
        super.setUp();
        deadline = block.timestamp + 1 hours;
    }

    /// @dev Signs the vault's own digest with `pk`.
    function _sign(AgentSpendingVault v, uint256 pk, address[] memory merchants, uint256 nonce)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest = v.hashGrantAuthorization(agent, merchants, 50 ether, 10 ether, expiry, nonce, deadline);
        (uint8 vv, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, vv);
    }

    function _activate(AgentSpendingVault v, address[] memory merchants, uint256 nonce, bytes memory sig) internal {
        v.activateSignedGrant(agent, merchants, 50 ether, 10 ether, expiry, nonce, deadline, sig);
    }

    /// @dev Independent re-implementation of the EIP-712 digest, to check the contract.
    function _expectedDigest(address v, uint256 chainId, address[] memory merchants, uint256 nonce)
        internal
        view
        returns (bytes32)
    {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("AgentSpendingVault"),
                keccak256("1"),
                chainId,
                v
            )
        );
        bytes32 structHash = keccak256(
            abi.encode(
                vault.GRANT_TYPEHASH(),
                agent,
                address(token),
                keccak256(abi.encodePacked(merchants)),
                50 ether,
                10 ether,
                expiry,
                nonce,
                deadline
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    // ----------------------------------------------------------------

    function test_Digest_MatchesIndependentEip712Encoding() public view {
        bytes32 got = vault.hashGrantAuthorization(agent, _stores(), 50 ether, 10 ether, expiry, NONCE, deadline);
        assertEq(got, _expectedDigest(address(vault), block.chainid, _stores(), NONCE));
    }

    function test_Signed_RelayerActivatesOwnerSignedGrant() public {
        bytes memory sig = _sign(vault, OWNER_PK, _stores(), NONCE);
        vm.expectEmit(true, true, true, false, address(vault));
        emit SignedGrantActivated(2, NONCE, relayer);
        vm.prank(relayer);
        _activate(vault, _stores(), NONCE, sig);

        assertEq(vault.currentGrantId(), 2);
        assertTrue(vault.nonceUsed(NONCE));
        assertEq(vault.getCurrentGrant().budget, 50 ether);
        _pay(freshMart, 10 ether, bytes32("signed-1"));
        assertEq(_remaining(), 40 ether);
    }

    function test_Signed_ReusedSignatureReverts() public {
        bytes memory sig = _sign(vault, OWNER_PK, _stores(), NONCE);
        _activate(vault, _stores(), NONCE, sig);
        vm.expectRevert(IAgentSpendingVault.NonceAlreadyUsed.selector);
        _activate(vault, _stores(), NONCE, sig);
    }

    function test_Signed_RevokedSignedGrantCannotBeReactivated() public {
        bytes memory sig = _sign(vault, OWNER_PK, _stores(), NONCE);
        _activate(vault, _stores(), NONCE, sig);
        vm.prank(owner);
        vault.revokePermissions();
        vm.expectRevert(IAgentSpendingVault.NonceAlreadyUsed.selector);
        _activate(vault, _stores(), NONCE, sig);
        assertTrue(vault.getCurrentGrant().revoked);
    }

    function test_Signed_OwnerCanCancelUnusedAuthorization() public {
        bytes memory sig = _sign(vault, OWNER_PK, _stores(), NONCE);
        vm.expectEmit(true, false, false, false, address(vault));
        emit NonceInvalidated(NONCE);
        vm.prank(owner);
        vault.invalidateNonce(NONCE);
        vm.expectRevert(IAgentSpendingVault.NonceAlreadyUsed.selector);
        _activate(vault, _stores(), NONCE, sig);
    }

    function test_Signed_OnlyOwnerCanCancelNonce() public {
        vm.prank(attacker);
        vm.expectRevert(IAgentSpendingVault.NotOwner.selector);
        vault.invalidateNonce(NONCE);
    }

    function test_Signed_CancelUsedNonceReverts() public {
        vm.startPrank(owner);
        vault.invalidateNonce(NONCE);
        vm.expectRevert(IAgentSpendingVault.NonceAlreadyUsed.selector);
        vault.invalidateNonce(NONCE);
        vm.stopPrank();
    }

    function test_Signed_ExpiredDeadlineReverts() public {
        bytes memory sig = _sign(vault, OWNER_PK, _stores(), NONCE);
        vm.warp(deadline + 1);
        vm.expectRevert(IAgentSpendingVault.SignatureExpired.selector);
        _activate(vault, _stores(), NONCE, sig);
    }

    function test_Signed_NonOwnerSignatureReverts() public {
        bytes memory sig = _sign(vault, 0xBADBAD, _stores(), NONCE);
        vm.expectRevert(IAgentSpendingVault.InvalidSignature.selector);
        _activate(vault, _stores(), NONCE, sig);
    }

    function test_Signed_TamperedMerchantListReverts() public {
        bytes memory sig = _sign(vault, OWNER_PK, _stores(), NONCE);
        address[] memory tampered = _stores();
        tampered[2] = attacker; // agent swaps in its own address
        vm.expectRevert(IAgentSpendingVault.InvalidSignature.selector);
        _activate(vault, tampered, NONCE, sig);
    }

    function test_Signed_TamperedBudgetReverts() public {
        bytes memory sig = _sign(vault, OWNER_PK, _stores(), NONCE);
        vm.expectRevert(IAgentSpendingVault.InvalidSignature.selector);
        vault.activateSignedGrant(agent, _stores(), 500 ether, 10 ether, expiry, NONCE, deadline, sig);
    }

    function test_Signed_WrongChainSignatureReverts() public {
        bytes memory sig = _sign(vault, OWNER_PK, _stores(), NONCE);
        vm.chainId(999); // same signature replayed on a fork with another chain id
        vm.expectRevert(IAgentSpendingVault.InvalidSignature.selector);
        _activate(vault, _stores(), NONCE, sig);
    }

    function test_Signed_WrongVaultSignatureReverts() public {
        vm.prank(owner);
        AgentSpendingVault other = new AgentSpendingVault(address(token));
        bytes memory sigForOther = _sign(other, OWNER_PK, _stores(), NONCE);
        vm.expectRevert(IAgentSpendingVault.InvalidSignature.selector);
        _activate(vault, _stores(), NONCE, sigForOther);
    }

    function test_Signed_MalformedSignatureReverts() public {
        vm.expectRevert(IAgentSpendingVault.InvalidSignature.selector);
        _activate(vault, _stores(), NONCE, hex"1234");
    }

    function test_Signed_InvalidGrantParamsStillRejected() public {
        // A valid signature cannot bypass grant validation (limit > budget here).
        bytes32 digest = vault.hashGrantAuthorization(agent, _stores(), 5 ether, 10 ether, expiry, NONCE, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_PK, digest);
        vm.expectRevert(IAgentSpendingVault.InvalidGrant.selector);
        vault.activateSignedGrant(agent, _stores(), 5 ether, 10 ether, expiry, NONCE, deadline, abi.encodePacked(r, s, v));
        assertFalse(vault.nonceUsed(NONCE)); // whole tx reverted, nonce not burned
    }
}
