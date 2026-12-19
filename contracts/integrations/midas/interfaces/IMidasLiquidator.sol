// SPDX-License-Identifier: GPL-2.0-or-later
// Gearbox Protocol. Generalized leverage for DeFi protocols
// (c) Gearbox Foundation, 2026.
pragma solidity ^0.8.23;

import {MultiCall} from "@gearbox-protocol/core-v3/contracts/interfaces/ICreditFacadeV3.sol";

import {IMidasTransferMaster} from "./IMidasTransferMaster.sol";

/// @title Midas liquidator interface
/// @notice Liquidation entry point that unlocks redeemer transfers for the duration of the liquidation
interface IMidasLiquidator is IMidasTransferMaster {
    /// @notice Thrown when a redeemer / depositor transfer call targets an adapter that is not registered in the
    ///         credit manager, whose gateway is of the wrong type, or whose transfer master is not this contract
    error NotValidGatewayException();

    /// @notice Liquidates a credit account, allowing the liquidator's calls to transfer its redeemers and depositors
    /// @param creditAccount Credit account to liquidate
    /// @param calls Liquidator-supplied multicall forwarded to the credit facade
    /// @param lossPolicyData Loss policy data forwarded to the credit facade
    /// @dev Every `transferRedeemer` / `transferDepositor` call in `calls` must target an adapter of the credit
    ///      account's credit manager whose gateway is of the matching type and uses this contract as transfer master
    function liquidateWithRedeemerTransfers(
        address creditAccount,
        MultiCall[] calldata calls,
        bytes memory lossPolicyData
    ) external;
}
