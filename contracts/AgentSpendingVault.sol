// SPDX-License-Identifier: MIT
pragma solidity 0.8.12;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

import "./interfaces/IAgentSpendingVault.sol";

/// @title AgentSpendingVault
/// @notice A user-funded vault that lets an AI shopping agent pay ONLY approved
///         merchants, within a per-payment cap and a cumulative budget, before an
///         expiry time, and only until the owner revokes it. Every rule is checked
///         on-chain, so a buggy, prompt-injected or key-compromised agent cannot
///         move more value than the owner delegated.
/// @dev Roles (RBAC):
///        - owner  : fixed at deployment; funds, grants, revokes, withdraws, cancels nonces.
///        - agent  : set per grant; may only call payMerchant.
///        - anyone : may submit an owner-SIGNED grant (EIP-712), e.g. the agent's relayer.
///      One grant is current at a time. Allowlists and request IDs are keyed by
///      grantId, so a new grant never inherits an old grant's merchants or replay state.
///      Not audited. Use mock tokens on a local Anvil chain only.
contract AgentSpendingVault is IAgentSpendingVault, EIP712, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ------------------------------------------------------------------
    // Constants
    // ------------------------------------------------------------------

    /// @notice Upper bound on allowlist size. Grant cost grows linearly with the
    ///         number of merchants (one SSTORE + one event each), so we bound it to
    ///         keep grant gas predictable and well under the block gas limit.
    uint256 public constant MAX_MERCHANTS = 20;

    /// @notice EIP-712 type of an owner-signed delegation. Chain id and this vault's
    ///         address are bound through the EIP-712 domain separator, the token is
    ///         bound explicitly, and `nonce` gives replay protection (EIP-712 itself
    ///         provides none).
    bytes32 public constant GRANT_TYPEHASH =
        keccak256(
            "GrantAuthorization(address agent,address token,address[] merchants,uint256 budget,uint256 perPaymentLimit,uint64 expiresAt,uint256 nonce,uint256 deadline)"
        );

    // ------------------------------------------------------------------
    // Immutable configuration
    // ------------------------------------------------------------------

    /// @notice The single ERC-20 token this vault holds and pays out.
    IERC20 public immutable token;
    /// @notice The user who controls the vault.
    address public immutable owner;

    // ------------------------------------------------------------------
    // Storage
    // ------------------------------------------------------------------

    /// @notice Current grant policy. Layout: agent, budget, remainingBudget,
    ///         perPaymentLimit, then expiresAt+active+revoked packed in one slot.
    Grant public grant;
    /// @notice Monotonic id of the current grant; 0 means no grant yet.
    uint256 public currentGrantId;

    /// @notice grantId => merchant => approved?
    mapping(uint256 => mapping(address => bool)) public approvedMerchant;
    /// @notice grantId => requestId => already paid?
    mapping(uint256 => mapping(bytes32 => bool)) public usedRequestId;
    /// @notice grantId => number of successful payments (for dashboards/analytics).
    mapping(uint256 => uint256) public paymentCount;
    /// @notice Owner signature nonces that are consumed or cancelled.
    ///         Unordered (ERC-3009 style) so the owner can pre-sign several grants.
    mapping(uint256 => bool) public nonceUsed;

    /// @dev grantId => merchant list, kept only so the dashboard can display it.
    mapping(uint256 => address[]) private _grantMerchants;

    // ------------------------------------------------------------------
    // Modifiers
    // ------------------------------------------------------------------

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ------------------------------------------------------------------
    // Constructor
    // ------------------------------------------------------------------

    /// @param tokenAddress Fixed ERC-20 token used for every deposit and payment.
    constructor(address tokenAddress) EIP712("AgentSpendingVault", "1") {
        if (tokenAddress == address(0)) revert InvalidAddress();
        owner = msg.sender;
        token = IERC20(tokenAddress);
    }

    // ------------------------------------------------------------------
    // Owner: funding and withdrawal
    // ------------------------------------------------------------------

    /// @notice Deposit tokens. The owner must first `approve` this vault on the token.
    function fund(uint256 amount) external override onlyOwner nonReentrant {
        if (amount == 0) revert InvalidAmount();
        token.safeTransferFrom(msg.sender, address(this), amount);
        emit VaultFunded(msg.sender, amount);
    }

    /// @notice Withdraw tokens at any time. This can leave less balance than the
    ///         grant's remaining budget; payments then fail the balance check.
    function withdrawUnused(uint256 amount) external override onlyOwner nonReentrant {
        if (amount == 0) revert InvalidAmount();
        if (amount > token.balanceOf(address(this))) revert InsufficientVaultBalance();
        token.safeTransfer(owner, amount);
        emit TokensWithdrawn(owner, amount);
    }

    // ------------------------------------------------------------------
    // Owner: delegation lifecycle
    // ------------------------------------------------------------------

    /// @notice Owner-submitted grant. Replaces any previous grant.
    /// @param agentAddress Account allowed to request merchant payments.
    /// @param merchants Addresses allowed to receive payments (1..MAX_MERCHANTS).
    /// @param budget Total the agent may spend in this grant.
    /// @param perPaymentLimit Maximum for each individual payment (<= budget).
    /// @param expiresAt Unix timestamp after which payments revert.
    function grantPermissions(
        address agentAddress,
        address[] calldata merchants,
        uint256 budget,
        uint256 perPaymentLimit,
        uint64 expiresAt
    ) external override onlyOwner {
        _setGrant(agentAddress, merchants, budget, perPaymentLimit, expiresAt);
    }

    /// @notice Block every later payment under the current grant.
    /// @dev Cannot undo payments mined earlier. A revoked grant cannot be revived;
    ///      the owner must issue a new grant (with a new id).
    function revokePermissions() external override onlyOwner {
        if (!grant.active || grant.revoked) revert GrantInactive();
        grant.revoked = true;
        emit PermissionsRevoked(currentGrantId);
    }

    /// @notice Cancel a signed-but-unused authorization so it can never be activated.
    function invalidateNonce(uint256 nonce) external override onlyOwner {
        if (nonceUsed[nonce]) revert NonceAlreadyUsed();
        nonceUsed[nonce] = true;
        emit NonceInvalidated(nonce);
    }

    // ------------------------------------------------------------------
    // Signed delegation (EIP-712)
    // ------------------------------------------------------------------

    /// @notice Activate a grant that the owner signed off-chain. Anyone may submit it
    ///         (typically the agent operator, who then pays the gas).
    /// @dev Checks: deadline, unused nonce, valid owner signature over all fields.
    ///      Effects: nonce consumed BEFORE the grant is written, so the same signature
    ///      can never be replayed, even after the grant is revoked or replaced.
    function activateSignedGrant(
        address agentAddress,
        address[] calldata merchants,
        uint256 budget,
        uint256 perPaymentLimit,
        uint64 expiresAt,
        uint256 nonce,
        uint256 deadline,
        bytes calldata signature
    ) external override {
        if (block.timestamp > deadline) revert SignatureExpired();
        if (nonceUsed[nonce]) revert NonceAlreadyUsed();

        bytes32 digest = hashGrantAuthorization(
            agentAddress, merchants, budget, perPaymentLimit, expiresAt, nonce, deadline
        );
        (address signer, ECDSA.RecoverError err) = ECDSA.tryRecover(digest, signature);
        if (err != ECDSA.RecoverError.NoError || signer != owner) revert InvalidSignature();

        nonceUsed[nonce] = true;
        _setGrant(agentAddress, merchants, budget, perPaymentLimit, expiresAt);
        emit SignedGrantActivated(currentGrantId, nonce, msg.sender);
    }

    /// @notice EIP-712 digest the owner signs (exposed for wallets, tests and the dashboard).
    function hashGrantAuthorization(
        address agentAddress,
        address[] calldata merchants,
        uint256 budget,
        uint256 perPaymentLimit,
        uint64 expiresAt,
        uint256 nonce,
        uint256 deadline
    ) public view returns (bytes32) {
        // EIP-712 encodes address[] as keccak256 of the 32-byte-padded elements,
        // which is exactly abi.encodePacked for an address array.
        bytes32 structHash = keccak256(
            abi.encode(
                GRANT_TYPEHASH,
                agentAddress,
                address(token),
                keccak256(abi.encodePacked(merchants)),
                budget,
                perPaymentLimit,
                expiresAt,
                nonce,
                deadline
            )
        );
        return _hashTypedDataV4(structHash);
    }

    /// @notice Domain separator (binds chain id + this vault's address).
    function domainSeparator() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    // ------------------------------------------------------------------
    // Agent: restricted payment
    // ------------------------------------------------------------------

    /// @notice Pay an approved merchant. This is the ONLY function the agent can use.
    /// @dev Order follows checks-effects-interactions, plus nonReentrant:
    ///      1) all policy checks; 2) consume request id and reduce budget;
    ///      3) token transfer; 4) event. A failed transfer reverts everything,
    ///      so no budget or request id is lost on failure.
    /// @param merchant Approved recipient.
    /// @param amount Positive amount not above the per-payment cap or remaining budget.
    /// @param requestId Non-zero id, unique within the grant (replay protection).
    function payMerchant(
        address merchant,
        uint256 amount,
        bytes32 requestId
    ) external override nonReentrant {
        Grant storage g = grant;
        uint256 gid = currentGrantId;

        // ---- Checks ----
        if (msg.sender != g.agent) revert NotAgent();
        if (!g.active || g.revoked) revert GrantInactive();
        if (block.timestamp >= g.expiresAt) revert GrantExpired();
        if (!approvedMerchant[gid][merchant]) revert MerchantNotApproved();
        if (requestId == bytes32(0)) revert RequestIdRequired();
        if (usedRequestId[gid][requestId]) revert DuplicateRequest();
        if (amount == 0) revert InvalidAmount();
        if (amount > g.perPaymentLimit) revert PaymentLimitExceeded();
        if (amount > g.remainingBudget) revert BudgetExceeded();
        if (amount > token.balanceOf(address(this))) revert InsufficientVaultBalance();

        // ---- Effects ----
        usedRequestId[gid][requestId] = true;
        g.remainingBudget -= amount;
        paymentCount[gid] += 1;

        // ---- Interaction ----
        token.safeTransfer(merchant, amount);
        emit PaymentExecuted(gid, requestId, merchant, amount);
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    /// @notice True if the current grant can still be used right now.
    function isPermissionActive() external view override returns (bool) {
        return grant.active && !grant.revoked && block.timestamp < grant.expiresAt;
    }

    /// @notice True if `merchant` is on the current grant's allowlist.
    function isMerchantApproved(address merchant) external view override returns (bool) {
        return approvedMerchant[currentGrantId][merchant];
    }

    /// @notice Full current policy.
    function getCurrentGrant() external view override returns (Grant memory) {
        return grant;
    }

    /// @notice Token balance held by the vault.
    function getVaultBalance() external view override returns (uint256) {
        return token.balanceOf(address(this));
    }

    /// @notice Merchant allowlist of the current grant.
    function getMerchants() external view override returns (address[] memory) {
        return _grantMerchants[currentGrantId];
    }

    /// @notice Amount spent so far under the current grant.
    function totalSpent() external view override returns (uint256) {
        return grant.budget - grant.remainingBudget;
    }

    // ------------------------------------------------------------------
    // Internal
    // ------------------------------------------------------------------

    /// @dev Shared validation + write path for owner-submitted and signed grants.
    function _setGrant(
        address agentAddress,
        address[] calldata merchants,
        uint256 budget,
        uint256 perPaymentLimit,
        uint64 expiresAt
    ) internal {
        if (agentAddress == address(0)) revert InvalidAddress();
        if (merchants.length > MAX_MERCHANTS) revert TooManyMerchants();
        if (
            merchants.length == 0 ||
            budget == 0 ||
            perPaymentLimit == 0 ||
            perPaymentLimit > budget ||
            expiresAt <= block.timestamp
        ) revert InvalidGrant();

        // A fresh id isolates allowlist and replay state from older grants.
        uint256 gid = currentGrantId + 1;
        currentGrantId = gid;
        grant = Grant({
            agent: agentAddress,
            budget: budget,
            remainingBudget: budget,
            perPaymentLimit: perPaymentLimit,
            expiresAt: expiresAt,
            active: true,
            revoked: false
        });

        address[] storage list = _grantMerchants[gid];
        for (uint256 i = 0; i < merchants.length; i++) {
            address m = merchants[i];
            // The vault itself is never a valid payee.
            if (m == address(0) || m == address(this)) revert InvalidAddress();
            if (!approvedMerchant[gid][m]) {
                approvedMerchant[gid][m] = true;
                list.push(m);
                emit MerchantApproved(gid, m);
            }
        }

        emit PermissionsGranted(gid, agentAddress, budget, perPaymentLimit, expiresAt);
    }
}
