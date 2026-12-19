// SPDX-License-Identifier: GPL-2.0-or-later
// Gearbox Protocol. Generalized leverage for DeFi protocols
// (c) Gearbox Foundation, 2026.
pragma solidity ^0.8.23;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {MidasDecimals} from "./MidasDecimals.sol";
import {IMidasRedemptionVault, RedemptionStatus} from "./interfaces/external/IMidasRedemptionVault.sol";
import {IMidasDataFeed} from "./interfaces/external/IMidasDataFeed.sol";
import {MidasPricingMode} from "./interfaces/IMidasRedemptionGateway.sol";

/// @title Midas redeemer
/// @notice Holds exactly one Midas redemption request on behalf of an account
/// @dev Deployed as a minimal clone by the gateway, one per request, so that requests settle and can be
///      transferred independently. All state changes go through the gateway.
contract MidasRedeemer {
    using SafeERC20 for IERC20;

    /// @notice Thrown when attempting to call a function from a caller other than the gateway.
    error CallerNotGatewayException();

    /// @notice Thrown when attempting to request a redemption from a used redeemer
    error AlreadyRequestedException();

    /// @notice Thrown when attempting to withdraw more tokens than the redeemer has
    error InsufficientBalanceException();

    /// @notice The account connected to this redeemer
    address public account;

    /// @notice The gateway that is using this redeemer
    address public immutable gateway;

    /// @notice The mToken redemption vault
    address public immutable midasRedemptionVault;

    /// @notice The data feed for the mToken, or zero address if pending requests are priced by the initial rate
    address public immutable mTokenDataFeed;

    /// @notice Pricing mode of pending redemption requests
    MidasPricingMode public immutable pricingMode;

    /// @notice Address of the mToken
    address public immutable mToken;

    /// @notice Address of the quote token redeemed from Midas
    address public immutable quoteToken;

    /// @notice Whether the redemption request was made with a non-zero instant share (hybrid)
    /// @dev Hybrid requests are tracked because, in `Average` pricing mode, their valuation depends drops as mToken rate decreases,
    ///      as such, they cannot be safely used as collateral and must be excluded from collateral computation.
    bool public isHybrid;

    /// @notice The request ID for the redemption request
    uint256 public requestId;

    /// @notice Whether this redeemer already submitted a redemption request
    bool public alreadyRequested;

    /// @notice The timestamp when the redemption request was started
    uint256 public redemptionStartTimestamp;

    /// @dev Reverts if a request has already been submitted through this contract
    modifier whenNotAlreadyRequested() {
        if (alreadyRequested) revert AlreadyRequestedException();
        _;
    }

    /// @dev Reverts if the caller is not the gateway that deployed this contract
    modifier gatewayOnly() {
        if (msg.sender != gateway) revert CallerNotGatewayException();
        _;
    }

    /// @notice Constructor
    /// @param _midasRedemptionVault Address of the Midas Redemption Vault
    /// @param _quoteToken Address of the quote token redeemed from Midas
    /// @param _pricingMode Pricing mode of pending redemption requests: the initial request rate in `Initial`,
    ///        the live mToken rate in `Live`, and the live rate net of the instant part in `Average`
    constructor(address _midasRedemptionVault, address _quoteToken, MidasPricingMode _pricingMode) {
        gateway = msg.sender;
        midasRedemptionVault = _midasRedemptionVault;
        mToken = IMidasRedemptionVault(_midasRedemptionVault).mToken();
        pricingMode = _pricingMode;
        mTokenDataFeed = _pricingMode == MidasPricingMode.Initial
            ? address(0)
            : IMidasRedemptionVault(_midasRedemptionVault).mTokenDataFeed();
        quoteToken = _quoteToken;
    }

    /// @notice Sets the account for this redeemer
    function setAccount(address _account) external gatewayOnly {
        account = _account;
    }

    /// @notice Requests a redemption of mToken for quote token
    /// @param amountMTokenIn Amount of mToken to redeem
    /// @dev One-shot: `requestId` identifies the single request this clone tracks and must never be overwritten
    function requestRedeem(uint256 amountMTokenIn) external gatewayOnly whenNotAlreadyRequested {
        IERC20(mToken).forceApprove(midasRedemptionVault, amountMTokenIn);
        requestId = IMidasRedemptionVault(midasRedemptionVault).redeemRequest(quoteToken, amountMTokenIn);
        alreadyRequested = true;
        redemptionStartTimestamp = block.timestamp;
        _sweepMToken();
    }

    /// @notice Requests a redemption of mToken for quote token, with non-zero instant share
    /// @param amountMTokenIn Amount of mToken to redeem
    /// @param instantShare Fraction (in bp) of the amount to redeem instantly
    /// @param minReceiveAmountInstantShare Minimum amount of quote token to receive for the instant share (in 18 decimal format)
    /// @dev Instant share is sent directly to `account`; delayed share recipient is this redeemer
    function requestRedeemHybrid(uint256 amountMTokenIn, uint256 instantShare, uint256 minReceiveAmountInstantShare)
        external
        gatewayOnly
        whenNotAlreadyRequested
    {
        IERC20(mToken).forceApprove(midasRedemptionVault, amountMTokenIn);
        (requestId,) = IMidasRedemptionVault(midasRedemptionVault)
            .redeemRequest(
                quoteToken, amountMTokenIn, address(this), instantShare, minReceiveAmountInstantShare, account
            );
        alreadyRequested = true;
        isHybrid = true;
        redemptionStartTimestamp = block.timestamp;
        _sweepMToken();
    }

    /// @notice Withdraws tokens to the connected account
    /// @param amount Amount of quote token to withdraw
    /// @dev Also sweeps any leftover mToken, in case Midas returns mToken to the redeemer for some reason.
    function withdraw(uint256 amount) external gatewayOnly {
        if (amount != 0) {
            if (IERC20(quoteToken).balanceOf(address(this)) < amount) revert InsufficientBalanceException();
            IERC20(quoteToken).safeTransfer(account, amount);
        }
        _sweepMToken();
    }

    /// @notice Returns the expected amount of quote token for the pending redemption request
    /// @dev Drops to zero as soon as Midas approves or rejects the request. On approval the value reappears as a
    ///      claimable balance; on rejection Midas returns nothing.
    /// @dev In `Initial` pricing mode, uses the initial `mTokenRate` from the request. In `Live` mode, uses the live
    ///      mToken data feed rate. In `Average` mode, applies the live rate to the whole request (instant and delayed
    ///      parts) and subtracts the value of the instant part at the initial rate, same as Midas does when approving
    ///      a request with `isAvgRate = true`; returns 0 if the instant part is already worth more than the total.
    /// @dev Always nets out the request's `feePercent` the same way `RedemptionVault._calcAndValidateRedeem` does.
    function pendingTokenOutAmount() external view returns (uint256) {
        (
            ,,
            RedemptionStatus status,
            uint256 feePercent,
            uint256 amountMToken,
            uint256 mTokenRate,
            uint256 tokenOutRate,
            uint256 amountMTokenInstant,,
        ) = IMidasRedemptionVault(midasRedemptionVault).redeemRequests(requestId);

        if (status != RedemptionStatus.PENDING) return 0;

        if (pricingMode == MidasPricingMode.Average) {
            return
                _calculateAveragePendingAmount(amountMToken, amountMTokenInstant, mTokenRate, tokenOutRate, feePercent);
        }

        if (mTokenDataFeed != address(0)) {
            mTokenRate = IMidasDataFeed(mTokenDataFeed).getDataInBase18();
        }

        return _calculateTokenOutAmount(amountMToken, mTokenRate, tokenOutRate, feePercent);
    }

    /// @notice Returns the status of the pending redemption request
    function requestStatus() external view returns (RedemptionStatus) {
        (,, RedemptionStatus status,,,,,,,) = IMidasRedemptionVault(midasRedemptionVault).redeemRequests(requestId);
        return status;
    }

    /// @notice Returns the amount of quote token that can be claimed
    /// @dev Simply the balance: Midas settles by transferring the output token here, with no callback to hook into
    function claimableTokenOutAmount() external view returns (uint256) {
        return IERC20(quoteToken).balanceOf(address(this));
    }

    /// @dev Converts an mToken amount into quote token at the given rates, net of the request fee
    /// @param amountMTokenIn Amount of mToken to convert
    /// @param mTokenRate mToken rate used for the conversion
    /// @param tokenOutRate Quote token rate used for the conversion
    /// @param feePercent Fee percent stored on the request (basis points, same as Midas `ONE_HUNDRED_PERCENT`)
    /// @return Amount of quote token in its native decimals (Midas quotes everything in 18)
    /// @dev Mirrors `RedemptionVault._calcAndValidateRedeem`: gross amount is `(mToken * mTokenRate) / tokenOutRate`,
    ///      fee is `gross * feePercent / 10_000`, and the returned amount is `(gross - fee)` converted to the quote
    ///      token's decimals
    function _calculateTokenOutAmount(
        uint256 amountMTokenIn,
        uint256 mTokenRate,
        uint256 tokenOutRate,
        uint256 feePercent
    ) internal view returns (uint256) {
        uint256 amount1e18 = (amountMTokenIn * mTokenRate) / tokenOutRate;
        return MidasDecimals.fromE18(quoteToken, _applyFee(amount1e18, feePercent));
    }

    /// @dev Calculates the value of the delayed part of a request in `Average` pricing mode, net of the request fee
    /// @param amountMToken Amount of mToken in the delayed part of the request
    /// @param amountMTokenInstant Amount of mToken that was redeemed instantly
    /// @param initialMTokenRate mToken rate stored on the request
    /// @param tokenOutRate Quote token rate stored on the request
    /// @param feePercent Fee percent stored on the request (basis points)
    /// @return Amount of quote token in its native decimals, or 0 if the instant part is worth at least the total
    function _calculateAveragePendingAmount(
        uint256 amountMToken,
        uint256 amountMTokenInstant,
        uint256 initialMTokenRate,
        uint256 tokenOutRate,
        uint256 feePercent
    ) internal view returns (uint256) {
        uint256 liveRate = IMidasDataFeed(mTokenDataFeed).getDataInBase18();

        uint256 targetTotalValue = ((amountMToken + amountMTokenInstant) * liveRate) / 1e18;
        uint256 instantPartValue = (amountMTokenInstant * initialMTokenRate) / 1e18;

        if (targetTotalValue <= instantPartValue) return 0;

        uint256 amount1e18 = ((targetTotalValue - instantPartValue) * 1e18) / tokenOutRate;
        return MidasDecimals.fromE18(quoteToken, _applyFee(amount1e18, feePercent));
    }

    /// @dev Applies the Midas redemption fee to a gross quote-token amount quoted in 18 decimals
    /// @param amount1e18 Gross amount of quote token in 18 decimals
    /// @param feePercent Fee percent stored on the request (basis points)
    /// @return Net amount of quote token in 18 decimals
    function _applyFee(uint256 amount1e18, uint256 feePercent) internal pure returns (uint256) {
        uint256 fee1e18 = (amount1e18 * feePercent) / 10_000;
        if (fee1e18 >= amount1e18) return 0;

        return amount1e18 - fee1e18;
    }

    /// @dev Returns any mToken left here to the account. A redeemer may have leftover mToken if Midas does not
    ///      consume the whole amount on redemption request, or has some airdrop mechanic. The transfer is optional
    ///      to avoid breaking withdrawals if, e.g., the mToken is paused.
    function _sweepMToken() internal {
        uint256 mTokenBalance = IERC20(mToken).balanceOf(address(this));
        if (mTokenBalance > 0) {
            mToken.call(abi.encodeCall(IERC20.transfer, (account, mTokenBalance)));
        }
    }
}
