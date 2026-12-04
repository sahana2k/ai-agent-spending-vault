// SPDX-License-Identifier: MIT
pragma solidity 0.8.12;

/// @title IAgentSpendingVault
/// @notice External interface, events and custom errors for the AI-agent spending vault.
/// @dev Keeping events and errors in the interface lets the Python agent, the React
///      dashboard and the Foundry tests share one source of truth for the ABI.
interface IAgentSpendingVault {
    // ------------------------------------------------------------------
    // Types
    // ------------------------------------------------------------------

    /// @notice Policy of the current (most recent) grant.
    /// @dev All amounts are in the token's smallest unit (18 decimals for MockToken).
    struct Grant {
        address agent;            // only account allowed to call payMerchant
        uint256 budget;           // total amount the agent may spend under this grant
        uint256 remainingBudget;  // budget minus successful payments
        uint256 perPaymentLimit;  // cap for any single payment
        uint64 expiresAt;         // unix time; payments at or after this revert
        bool active;              // true once any grant exists
        bool revoked;             // set by the owner; a revoked grant can never be revived
    }

    // ------------------------------------------------------------------
    // Events (indexed fields are the ones the dashboard and merchants filter on)
    // ------------------------------------------------------------------

    event VaultFunded(address indexed owner, uint256 amount);
    event PermissionsGranted(
        uint256 indexed grantId,
        address indexed agent,
        uint256 budget,
        uint256 perPaymentLimit,
        uint64 expiresAt
    );
    event MerchantApproved(uint256 indexed grantId, address indexed merchant);
    event SignedGrantActivated(uint256 indexed grantId, uint256 indexed nonce, address indexed submitter);
    event NonceInvalidated(uint256 indexed nonce);
    event PaymentExecuted(
        uint256 indexed grantId,
        bytes32 indexed requestId,
        address indexed merchant,
        uint256 amount
    );
    event PermissionsRevoked(uint256 indexed grantId);
    event TokensWithdrawn(address indexed owner, uint256 amount);

    // ------------------------------------------------------------------
    // Errors (cheaper than revert strings and easy to decode off-chain)
    // ------------------------------------------------------------------

    error NotOwner();
    error NotAgent();
    error InvalidAddress();
    error InvalidAmount();
    error InvalidGrant();
    error TooManyMerchants();
    error GrantInactive();
    error GrantExpired();
    error MerchantNotApproved();
    error PaymentLimitExceeded();
    error BudgetExceeded();
    error InsufficientVaultBalance();
    error DuplicateRequest();
    error RequestIdRequired();
    error SignatureExpired();
    error NonceAlreadyUsed();
    error InvalidSignature();

    // ------------------------------------------------------------------
    // Owner functions
    // ------------------------------------------------------------------

    function fund(uint256 amount) external;

    function grantPermissions(
        address agentAddress,
        address[] calldata merchants,
        uint256 budget,
        uint256 perPaymentLimit,
        uint64 expiresAt
    ) external;

    function revokePermissions() external;

    function withdrawUnused(uint256 amount) external;

    function invalidateNonce(uint256 nonce) external;

    // ------------------------------------------------------------------
    // Signed delegation (EIP-712) - anyone may submit an owner-signed grant
    // ------------------------------------------------------------------

    function activateSignedGrant(
        address agentAddress,
        address[] calldata merchants,
        uint256 budget,
        uint256 perPaymentLimit,
        uint64 expiresAt,
        uint256 nonce,
        uint256 deadline,
        bytes calldata signature
    ) external;

    // ------------------------------------------------------------------
    // Agent function
    // ------------------------------------------------------------------

    function payMerchant(address merchant, uint256 amount, bytes32 requestId) external;

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    function isPermissionActive() external view returns (bool);

    function isMerchantApproved(address merchant) external view returns (bool);

    function getCurrentGrant() external view returns (Grant memory);

    function getVaultBalance() external view returns (uint256);

    function getMerchants() external view returns (address[] memory);

    function totalSpent() external view returns (uint256);
}
