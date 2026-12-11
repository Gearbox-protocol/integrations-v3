// SPDX-License-Identifier: GPL-2.0-or-later
// Gearbox Protocol. Generalized leverage for DeFi protocols
// (c) Gearbox Foundation, 2026.
pragma solidity ^0.8.23;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {NotImplementedException} from "@gearbox-protocol/core-v3/contracts/interfaces/IExceptions.sol";
import {RAY, PERCENTAGE_FACTOR} from "@gearbox-protocol/core-v3/contracts/libraries/Constants.sol";

import {AbstractAdapter} from "../common/AbstractAdapter.sol";

import {IMidasRedemptionGateway} from "./interfaces/IMidasRedemptionGateway.sol";
import {IMidasRedemptionGatewayAdapter} from "./interfaces/IMidasRedemptionGatewayAdapter.sol";

/// @title Midas Redemption Gateway adapter
/// @notice Implements delayed-redemption logic for the Midas redemption gateway and handles redemption phantom tokens
contract MidasRedemptionGatewayAdapter is AbstractAdapter, IMidasRedemptionGatewayAdapter {
    bytes32 public constant override contractType = "ADAPTER::MIDAS_REDEEM_GATEWAY";
    uint256 public constant override version = 3_13;

    /// @notice mToken
    address public immutable override mToken;

    /// @notice Gateway address (same as the adapter's target contract)
    address public immutable override gateway;

    /// @notice Quote token used for redemption
    address public immutable override quoteToken;

    /// @notice Redemption phantom token
    address public immutable override phantomToken;

    /// @dev Without a phantom token there is nothing to price pending redemptions with, so a credit account would
    ///      lose the value of everything it sends to the gateway — the whole delayed flow is disabled instead
    modifier whenPhantomTokenSet() {
        if (phantomToken == address(0)) revert PhantomTokenNotSetException();
        _;
    }

    /// @notice Constructor
    /// @param _creditManager Credit manager address
    /// @param _gateway Midas gateway address
    constructor(address _creditManager, address _gateway) AbstractAdapter(_creditManager, _gateway) {
        gateway = _gateway;
        mToken = IMidasRedemptionGateway(_gateway).mToken();
        quoteToken = IMidasRedemptionGateway(_gateway).quoteToken();
        phantomToken = IMidasRedemptionGateway(_gateway).phantomToken();

        _getMaskOrRevert(mToken);
        _getMaskOrRevert(quoteToken);
        if (phantomToken != address(0)) _getMaskOrRevert(phantomToken);
    }

    /// @notice Grants the greenlisted role to the credit account via the gateway
    function receiveGreenlist() external override creditFacadeOnly returns (bool) {
        _execute(abi.encodeCall(IMidasRedemptionGateway.receiveGreenlist, ()));
        return false;
    }

    /// @notice Requests a redemption of mToken for quote token
    /// @param amountMTokenIn Amount of mToken to redeem
    /// @dev Returns `true` to allow safe pricing for the redemption phantom token
    function redeemRequest(uint256 amountMTokenIn)
        external
        override
        creditFacadeOnly
        whenPhantomTokenSet
        returns (bool)
    {
        _redeemRequest(amountMTokenIn, "");
        return true;
    }

    /// @notice Requests a redemption of mToken for quote token with extra logging data
    /// @param amountMTokenIn Amount of mToken to redeem
    /// @param extraData Additional redemption data to log
    /// @dev Returns `true` to allow safe pricing for the redemption phantom token
    function redeemRequest(uint256 amountMTokenIn, bytes calldata extraData)
        external
        override
        creditFacadeOnly
        whenPhantomTokenSet
        returns (bool)
    {
        _redeemRequest(amountMTokenIn, extraData);
        return true;
    }

    /// @notice Requests a redemption of the entire mToken balance, except the specified amount
    /// @param leftoverAmount Amount of mToken to keep in the account
    /// @dev Does nothing and returns `false` if the balance does not exceed `leftoverAmount`,
    ///      otherwise returns `true` to allow safe pricing for the redemption phantom token
    function redeemRequestDiff(uint256 leftoverAmount)
        external
        override
        creditFacadeOnly
        whenPhantomTokenSet
        returns (bool)
    {
        address creditAccount = _creditAccount();
        uint256 balance = IERC20(mToken).balanceOf(creditAccount);
        if (balance > leftoverAmount) {
            unchecked {
                _redeemRequest(balance - leftoverAmount, "");
            }
            return true;
        }
        return false;
    }

    /// @notice Requests a redemption of the entire mToken balance, except the specified amount
    /// @param leftoverAmount Amount of mToken to keep in the account
    /// @param extraData Additional redemption data to log
    /// @dev Does nothing and returns `false` if the balance does not exceed `leftoverAmount`,
    ///      otherwise returns `true` to allow safe pricing for the redemption phantom token
    function redeemRequestDiff(uint256 leftoverAmount, bytes calldata extraData)
        external
        override
        creditFacadeOnly
        whenPhantomTokenSet
        returns (bool)
    {
        address creditAccount = _creditAccount();
        uint256 balance = IERC20(mToken).balanceOf(creditAccount);
        if (balance > leftoverAmount) {
            unchecked {
                _redeemRequest(balance - leftoverAmount, extraData);
            }
            return true;
        }
        return false;
    }

    /// @dev Approves mToken to the gateway and requests a redemption
    /// @param amountMTokenIn Amount of mToken to redeem
    /// @param extraData Additional redemption data to log
    function _redeemRequest(uint256 amountMTokenIn, bytes memory extraData) internal {
        _executeSwapSafeApprove(
            mToken, abi.encodeCall(IMidasRedemptionGateway.requestRedeem, (amountMTokenIn, extraData))
        );
    }

    /// @notice Requests a redemption of mToken for quote token with part of redemption immediately fulfilled
    /// @param amountMTokenIn Amount of mToken to redeem
    /// @param instantShare Fraction (in bp) of the amount to redeem instantly
    /// @param minReceiveAmountInstantShare Minimum amount of quote token to receive for the instant share
    /// @dev Returns `true` to allow safe pricing for the redemption phantom token.
    ///      Reverts in the gateway if it is configured with `MidasPricingMode.Average`.
    function redeemRequestHybrid(uint256 amountMTokenIn, uint256 instantShare, uint256 minReceiveAmountInstantShare)
        external
        override
        creditFacadeOnly
        whenPhantomTokenSet
        returns (bool)
    {
        _redeemRequestHybrid(amountMTokenIn, instantShare, minReceiveAmountInstantShare, "");
        return true;
    }

    /// @notice Requests a redemption of mToken for quote token with part of redemption immediately fulfilled
    /// @param amountMTokenIn Amount of mToken to redeem
    /// @param instantShare Fraction (in bp) of the amount to redeem instantly
    /// @param minReceiveAmountInstantShare Minimum amount of quote token to receive for the instant share
    /// @param extraData Additional redemption data to log
    /// @dev Returns `true` to allow safe pricing for the redemption phantom token.
    ///      Reverts in the gateway if it is configured with `MidasPricingMode.Average`.
    function redeemRequestHybrid(
        uint256 amountMTokenIn,
        uint256 instantShare,
        uint256 minReceiveAmountInstantShare,
        bytes memory extraData
    ) external override creditFacadeOnly whenPhantomTokenSet returns (bool) {
        _redeemRequestHybrid(amountMTokenIn, instantShare, minReceiveAmountInstantShare, extraData);
        return true;
    }

    /// @notice Requests a redemption of the entire mToken balance, except the specified amount, with part of redemption immediately fulfilled
    /// @param leftoverAmount Amount of mToken to keep in the account
    /// @param instantShare Fraction (in bp) of the amount to redeem instantly
    /// @param minInstantRateRAY Minimum exchange rate from mToken to quote token for the instant share (RAY)
    /// @dev Does nothing and returns `false` if the balance does not exceed `leftoverAmount`,
    ///      otherwise returns `true` to allow safe pricing for the redemption phantom token.
    ///      The minimum amount of quote token for the instant share is derived from `minInstantRateRAY`.
    ///      Reverts in the gateway if it is configured with `MidasPricingMode.Average`.
    function redeemRequestHybridDiff(uint256 leftoverAmount, uint256 instantShare, uint256 minInstantRateRAY)
        external
        override
        creditFacadeOnly
        whenPhantomTokenSet
        returns (bool)
    {
        address creditAccount = _creditAccount();
        uint256 balance = IERC20(mToken).balanceOf(creditAccount);
        if (balance > leftoverAmount) {
            unchecked {
                _redeemRequestHybrid(
                    balance - leftoverAmount,
                    instantShare,
                    _getMinInstantAmount(balance - leftoverAmount, instantShare, minInstantRateRAY),
                    ""
                );
            }
            return true;
        }
        return false;
    }

    /// @notice Requests a redemption of the entire mToken balance, except the specified amount, with part of redemption immediately fulfilled
    /// @param leftoverAmount Amount of mToken to keep in the account
    /// @param instantShare Fraction (in bp) of the amount to redeem instantly
    /// @param minInstantRateRAY Minimum exchange rate from mToken to quote token for the instant share (RAY)
    /// @param extraData Additional redemption data to log
    /// @dev Does nothing and returns `false` if the balance does not exceed `leftoverAmount`,
    ///      otherwise returns `true` to allow safe pricing for the redemption phantom token.
    ///      The minimum amount of quote token for the instant share is derived from `minInstantRateRAY`.
    ///      Reverts in the gateway if it is configured with `MidasPricingMode.Average`.
    function redeemRequestHybridDiff(
        uint256 leftoverAmount,
        uint256 instantShare,
        uint256 minInstantRateRAY,
        bytes memory extraData
    ) external override creditFacadeOnly whenPhantomTokenSet returns (bool) {
        address creditAccount = _creditAccount();
        uint256 balance = IERC20(mToken).balanceOf(creditAccount);
        if (balance > leftoverAmount) {
            unchecked {
                _redeemRequestHybrid(
                    balance - leftoverAmount,
                    instantShare,
                    _getMinInstantAmount(balance - leftoverAmount, instantShare, minInstantRateRAY),
                    extraData
                );
            }
            return true;
        }
        return false;
    }

    /// @dev Approves mToken to the gateway and requests a hybrid redemption
    /// @param amountMTokenIn Amount of mToken to redeem
    /// @param instantShare Fraction (in bp) of the amount to redeem instantly
    /// @param minReceiveAmountInstantShare Minimum amount of quote token to receive for the instant share
    /// @param extraData Additional redemption data to log
    function _redeemRequestHybrid(
        uint256 amountMTokenIn,
        uint256 instantShare,
        uint256 minReceiveAmountInstantShare,
        bytes memory extraData
    ) internal {
        _executeSwapSafeApprove(
            mToken,
            abi.encodeCall(
                IMidasRedemptionGateway.requestRedeemHybrid,
                (amountMTokenIn, instantShare, minReceiveAmountInstantShare, extraData)
            )
        );
    }

    /// @notice Withdraws redeemed tokens from the gateway
    /// @param amount Amount to withdraw
    function withdraw(uint256 amount) external override creditFacadeOnly whenPhantomTokenSet returns (bool) {
        _withdraw(amount);
        return false;
    }

    /// @dev Withdraws `amount` of quote token from the gateway to the credit account
    /// @param amount Amount to withdraw
    function _withdraw(uint256 amount) internal {
        _execute(abi.encodeCall(IMidasRedemptionGateway.withdraw, (amount)));
    }

    /// @notice Withdraws tokens from a specific redeemer
    /// @param redeemer The redeemer to withdraw from
    /// @param amount The amount to withdraw
    function withdrawFromRedeemer(address redeemer, uint256 amount)
        external
        override
        creditFacadeOnly
        whenPhantomTokenSet
        returns (bool)
    {
        _execute(abi.encodeCall(IMidasRedemptionGateway.withdrawFromRedeemer, (redeemer, amount)));
        return false;
    }

    /// @notice Transfers a redeemer to a new account
    /// @param redeemer The redeemer to transfer
    /// @param newAccount The new account to transfer the redeemer to
    function transferRedeemer(address redeemer, address newAccount)
        external
        override
        creditFacadeOnly
        whenPhantomTokenSet
        returns (bool)
    {
        _execute(abi.encodeCall(IMidasRedemptionGateway.transferRedeemer, (redeemer, newAccount)));
        return true;
    }

    /// @notice Withdraws phantom token balance for its tracked output token
    /// @param token Phantom token address
    /// @param amount Amount to withdraw
    function withdrawPhantomToken(address token, uint256 amount)
        external
        override
        creditFacadeOnly
        whenPhantomTokenSet
        returns (bool)
    {
        if (token != phantomToken) revert IncorrectStakedPhantomTokenException();

        _withdraw(amount);
        return false;
    }

    /// @notice Deposits phantom token — always reverts, a redemption cannot be un-requested
    function depositPhantomToken(address, uint256)
        external
        view
        override
        creditFacadeOnly
        whenPhantomTokenSet
        returns (bool)
    {
        revert NotImplementedException();
    }

    /// @notice Serialized adapter parameters
    function serialize() external view returns (bytes memory serializedData) {
        serializedData = abi.encode(creditManager, targetContract, gateway, mToken, quoteToken, phantomToken);
    }

    /// @dev Converts a minimum exchange rate into a minimum quote token amount for the instant share:
    ///      `amountMTokenIn * instantShare / PERCENTAGE_FACTOR * minInstantRateRAY / RAY`
    /// @param amountMTokenIn Total amount of mToken to redeem
    /// @param instantShare Fraction (in bp) of the amount to redeem instantly
    /// @param minInstantRateRAY Minimum exchange rate from mToken to quote token for the instant share (RAY)
    function _getMinInstantAmount(uint256 amountMTokenIn, uint256 instantShare, uint256 minInstantRateRAY)
        internal
        pure
        returns (uint256)
    {
        return (amountMTokenIn * instantShare * minInstantRateRAY) / (PERCENTAGE_FACTOR * RAY);
    }
}
