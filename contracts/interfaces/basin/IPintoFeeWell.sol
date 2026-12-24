// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {IWell, IERC20} from "contracts/interfaces/basin/IWell.sol";
import {IPintoFeeSettings} from "contracts/interfaces/basin/IPintoFeeSettings.sol";

/** @notice Pinto Well extension with buy-and-burn fees and protocol-validated Silo removal. */
interface IPintoFeeWell is IWell {
    /// @notice Signed native quote atoms with 18 extra decimals; invalidity changes
    /// whenever the implementation cannot authenticate a committed trading interval.
    function tradingFlow()
        external
        view
        returns (uint256 version, int256 cumulative, uint256 invalidity);

    function swapFeeBps() external view returns (uint256);

    function feeSettings() external view returns (IPintoFeeSettings);

    function pintoProtocol() external view returns (address);

    function pintoToken() external pure returns (IERC20);

    function pintoWellImplementation() external view returns (address);

    function getAddPintoLiquidityFromProtocolOut(
        uint256 pintoAmountIn
    ) external view returns (uint256 lpAmountOut);

    function removePintoLiquidityFromProtocol(
        uint256 lpAmountIn,
        uint256 minPintoAmountOut,
        uint256 deadline
    ) external returns (uint256 pintoAmountOut);

    function getRemovePintoLiquidityFromProtocolOut(
        uint256 lpAmountIn
    ) external view returns (uint256 pintoAmountOut);

    /// @notice Paired-token-only LP exit paid only to the authenticated protocol.
    function removePairedLiquidityFromProtocol(
        uint256 lpAmountIn,
        uint256 minAmountOut,
        uint256 deadline
    ) external returns (uint256 amountOut);

    function getRemovePairedLiquidityFromProtocolOut(
        uint256 lpAmountIn
    ) external view returns (uint256 amountOut);

    /// @notice Pinto-only input, paired-token output paid only to the authenticated protocol.
    function swapPintoFromProtocol(
        uint256 pintoAmountIn,
        uint256 minAmountOut,
        uint256 deadline
    ) external returns (uint256 amountOut);

    function getSwapPintoFromProtocolOut(
        uint256 pintoAmountIn
    ) external view returns (uint256 amountOut);
}
