// SPDX-License-Identifier: GPL-2.0-or-later
// Gearbox Protocol. Generalized leverage for DeFi protocols
// (c) Gearbox Foundation, 2026.
pragma solidity ^0.8.23;

import {IVersion} from "@gearbox-protocol/core-v3/contracts/interfaces/base/IVersion.sol";
import {ICAChecker} from "../../common/interfaces/ICAChecker.sol";
import {IRedemptionLogging} from "../../common/interfaces/IRedemptionLogging.sol";

/// @dev Bounds the loops that iterate an account's pending redeemers, `withdraw` above all
uint256 constant MAX_PENDING_REDEEMERS_PER_ACCOUNT = 10;

/// @notice Access mode for a Midas gateway deployment
enum MidasMode {
    /// @dev No Midas access control; credit accounts from the allowed market configurator may interact
    Permissionless,
    /// @dev Access-controlled vaults; credit accounts must belong to a market configurator,
    ///      but borrowers are not required to be greenlisted
    RestrictedInterface,
    /// @dev Access-controlled vaults; credit accounts must belong to a market configurator
    ///      and borrowers must be greenlisted
    Permissioned
}

/// @notice Pricing mode for pending (delayed) Midas requests
enum MidasPricingMode {
    /// @dev Pending requests are priced by the initial mToken rate stored on the request
    Initial,
    /// @dev Pending requests are priced by the live mToken rate from the mToken data feed
    Live,
    /// @dev Pending requests are priced by the average rate: the live mToken rate from the mToken data feed is
    ///      applied to the whole request (instant and delayed parts), and the value already received for the
    ///      instant part (at the initial rate stored on the request) is subtracted. This mirrors how Midas approves
    ///      hybrid requests with `isAvgRate = true`. For fully-delayed requests, this is equivalent to live pricing.
    ///      Hybrid redeemers / depositors cannot be transferred to another account in this mode, and their pending
    ///      amounts are excluded from `pendingAndClaimableTokenOutAmounts` (and therefore from phantom token balance).
    Average
}

/// @title Midas Redemption Gateway interface
/// @notice External interface of the Midas delayed-redemption gateway
interface IMidasRedemptionGateway is IVersion, ICAChecker, IRedemptionLogging {
    /// @dev Thrown when attempting to transfer a redeemer to a new account without permission
    error RedeemerTransferNotAllowedException();
    /// @dev Thrown when attempting to transfer a redeemer to a new account that is not greenlisted
    error NewAccountNotGreenlistedException();
    /// @dev Thrown when a non-owner attempts to manage a redeemer
    error RedeemerNotOwnedByAccountException();
    /// @dev Thrown when a non-permissionless mode is configured but the Midas vault has no access control
    error AccessControlNotSetException();
    /// @dev Thrown when attempting to create a new redeemer for an account that has too many pending redeemers
    error MaxPendingRedeemersPerAccountException();
    /// @dev Thrown when attempting to withdraw more tokens than all account's redeemers have
    error InsufficientBalanceException();
    /// @dev Thrown when attempting to request a greenlist in a non-permissioned mode
    error GreenlistRequestedInNonPermissionedModeException();

    /// @notice Address of the mToken
    function mToken() external view returns (address);

    /// @notice Address of the quote token used for redemption
    function quoteToken() external view returns (address);

    /// @notice Address of the redemption phantom token
    function phantomToken() external view returns (address);

    /// @notice Address of the transfer master that can enable redeemer transfers (e.g. during liquidations)
    function transferMaster() external view returns (address);

    /// @notice Address of the Midas access control contract
    function accessControl() external view returns (address);

    /// @notice Access mode of the gateway
    function mode() external view returns (MidasMode);

    /// @notice Pricing mode of pending redemption requests
    function pricingMode() external view returns (MidasPricingMode);

    /// @notice Identifier of the vault's greenlisted role in Midas access control
    function greenlistedRole() external view returns (bytes32);

    /// @notice Address of the Midas redemption vault
    function midasRedemptionVault() external view returns (address);

    /// @notice Requests a redemption of mToken for quote token
    /// @param amountMTokenIn Amount of mToken to redeem
    /// @param extraData Additional redemption data to log
    function requestRedeem(uint256 amountMTokenIn, bytes calldata extraData) external;

    /// @notice Requests a redemption of mToken for quote token with part of redemption immediately fulfilled
    /// @param amountMTokenIn Amount of mToken to redeem
    /// @param instantShare Fraction (in bp) of the amount to redeem instantly
    /// @param minReceiveAmountInstantShare Minimum amount of quote token to receive for the instant share
    /// @param extraData Additional redemption data to log
    function requestRedeemHybrid(
        uint256 amountMTokenIn,
        uint256 instantShare,
        uint256 minReceiveAmountInstantShare,
        bytes calldata extraData
    ) external;

    /// @notice Withdraws tokens from fulfilled redemption requests
    /// @param amount Amount of quote token to withdraw
    function withdraw(uint256 amount) external;

    /// @notice Withdraws tokens from a specific redeemer
    /// @param redeemer The redeemer to withdraw from
    /// @param amount The amount to withdraw
    function withdrawFromRedeemer(address redeemer, uint256 amount) external;

    /// @notice Transfers a redeemer to a new account
    /// @param redeemer The redeemer to transfer
    /// @param newAccount The new account to transfer the redeemer to
    /// @dev Redeemers with hybrid requests cannot be transferred in `MidasPricingMode.Average`
    function transferRedeemer(address redeemer, address newAccount) external;

    /// @notice Grants the greenlisted role to the calling eligible credit account
    function receiveGreenlist() external;

    /// @notice Returns the pending and claimable amounts of quote token for an account, across all counted redeemers
    /// @dev Pending amounts are valued according to the gateway's pricing mode: the initial `mTokenRate` stored on
    ///      the redemption request in `Initial`, the live mToken data feed rate in `Live`, and the live rate applied
    ///      to the whole request net of the instant part in `Average`.
    ///      In every mode the request's fixed `feePercent` is netted out, matching Midas redemption payouts.
    /// @dev In `Average` pricing mode, pending amounts of hybrid redeemers are excluded (valued as zero for collateral);
    ///      claimable amounts are still counted. In other modes, and for non-hybrid redeemers, pending amounts are
    ///      included as usual.
    /// @param account Account to check
    /// @return pendingAmount Pending amount of quote token
    /// @return claimableAmount Claimable amount of quote token
    function pendingAndClaimableTokenOutAmounts(address account)
        external
        view
        returns (uint256 pendingAmount, uint256 claimableAmount);

    /// @notice Returns the pending redeemers for an account
    /// @param account The account to check
    /// @return redeemers The pending redeemers for the account
    function pendingRedeemers(address account) external view returns (address[] memory redeemers);

    /// @notice Returns all redeemers for an account
    /// @param account The account to check
    /// @return redeemers The redeemers for the account
    function redeemers(address account) external view returns (address[] memory redeemers);

    /// @notice Returns whether a credit account owner can redeem mTokens, and the mToken address
    function isEligibleAccountOwner(address account) external view returns (bool, address);
}
