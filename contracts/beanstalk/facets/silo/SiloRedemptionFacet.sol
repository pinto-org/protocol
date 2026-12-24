// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {TokenSilo} from "./abstract/TokenSilo.sol";
import {Invariable} from "contracts/beanstalk/Invariable.sol";
import {SiloRedemption} from "contracts/beanstalk/storage/System.sol";
import {ISiloRedemption} from "contracts/interfaces/ISiloRedemption.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {LibSiloRedemption} from "contracts/libraries/Silo/LibSiloRedemption.sol";
import {LibDiamond} from "contracts/libraries/LibDiamond.sol";
import {LibSilo} from "contracts/libraries/Silo/LibSilo.sol";
import {LibTractor} from "contracts/libraries/LibTractor.sol";
import {LibTransfer} from "contracts/libraries/Token/LibTransfer.sol";

/// @notice Atomic redemption/sale of qualified Silo deposits. Does not grant reusable fee credits,
/// exempt arbitrary swaps, or change the existing withdrawDeposit(s) ABI/behavior.
contract SiloRedemptionFacet is ISiloRedemption, Invariable, TokenSilo {
    using SafeERC20 for IERC20;

    function getSiloRedemptionPolicy()
        external
        view
        returns (uint96 minGrownStalkPerBdv, uint32 initializedSeason)
    {
        SiloRedemption storage policy = s.sys.siloRedemption;
        return (policy.minGrownStalkPerBdv, policy.initializedSeason);
    }

    /// @notice X applies to both smoothing and the threshold at the next Sunrise.
    function configureSiloRedemptionEma(
        uint16 seasons
    ) external payable fundsSafu noNetFlow noSupplyChange nonReentrant {
        LibDiamond.enforceIsOwnerOrContract();
        LibSiloRedemption.EmaState storage e = LibSiloRedemption.emaState();
        if (e.configuredSeasons == 0) revert SiloRedemptionNotInitialized();
        if (seasons == 0) revert SiloRedemptionInvalidEmaSeasons();
        e.configuredSeasons = seasons;
        emit SiloRedemptionEmaConfigured(seasons);
    }

    /// @notice EMA is scaled by 1e18; active X/threshold change only at Sunrise.
    function getSiloRedemptionEmaState()
        external
        view
        returns (
            uint128 meanScaled,
            uint16 activeSeasons,
            uint16 configuredSeasons,
            uint32 lastSeason
        )
    {
        LibSiloRedemption.EmaState storage e = LibSiloRedemption.emaState();
        return (e.meanScaled, e.activeSeasons, e.configuredSeasons, e.lastSeason);
    }

    function isSiloRedemptionWell(address well) external view returns (bool) {
        return LibSiloRedemption.enabled(well);
    }

    function getRedeemDepositsToPintoOut(
        address account,
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts
    ) external view returns (uint256 pintoAmountOut) {
        uint256 lpAmount = LibSiloRedemption.validateBatch(account, well, stems, amounts);
        return IPintoFeeWell(well).getRemovePintoLiquidityFromProtocolOut(lpAmount);
    }

    function redeemDepositsToPinto(
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts,
        uint256 minPintoAmountOut,
        uint256 deadline,
        LibTransfer.To mode
    )
        external
        payable
        fundsSafu
        noSupplyChange
        oneOutFlow(well)
        nonReentrant
        returns (uint256 pintoAmountOut)
    {
        return _redeem(well, stems, amounts, minPintoAmountOut, deadline, mode);
    }

    function _redeem(
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts,
        uint256 minPintoAmountOut,
        uint256 deadline,
        LibTransfer.To mode
    ) private returns (uint256 pintoAmountOut) {
        require(!s.sys.paused, "Silo redemption: paused");
        if (block.timestamp > deadline) revert SiloRedemptionExpired();
        address account = LibTractor._user();
        uint256 lpAmount = LibSiloRedemption.validateBatch(account, well, stems, amounts);
        LibSilo._mow(account, well);
        // Reuses all normal deposit-removal hooks, index accounting and Stalk burns.
        // LP stays in Diamond custody and is burned by the Well in this same call.
        _withdrawDeposits(account, well, stems, amounts);
        pintoAmountOut = _removeLiquidity(well, lpAmount, minPintoAmountOut, deadline);
        LibTransfer.sendToken(IERC20(s.sys.bean), pintoAmountOut, account, mode);
        emit SiloDepositsRedeemed(account, well, lpAmount, pintoAmountOut, mode);
    }

    function _removeLiquidity(
        address well,
        uint256 lpAmount,
        uint256 minPintoAmountOut,
        uint256 deadline
    ) private returns (uint256 pintoAmountOut) {
        IERC20 pinto = IERC20(s.sys.bean);
        uint256 pintoBefore = pinto.balanceOf(address(this));
        uint256 lpBefore = IERC20(well).balanceOf(address(this));
        uint256[] memory reservesBefore = IPintoFeeWell(well).getReserves();
        pintoAmountOut = IPintoFeeWell(well).removePintoLiquidityFromProtocol(
            lpAmount,
            minPintoAmountOut,
            deadline
        );
        if (
            pinto.balanceOf(address(this)) != pintoBefore + pintoAmountOut ||
            IERC20(well).balanceOf(address(this)) + lpAmount != lpBefore ||
            pintoAmountOut < minPintoAmountOut
        ) revert SiloRedemptionBalanceMismatch();
        LibSiloRedemption.recordPintoRedemptionMove(
            well,
            reservesBefore,
            IPintoFeeWell(well).getReserves()
        );
    }

    function getRedeemDepositsToPairedTokenOut(
        address account,
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts
    ) external view returns (address tokenOut, uint256 amountOut) {
        uint256 lpAmount = LibSiloRedemption.validateBatch(account, well, stems, amounts);
        tokenOut = address(IPintoFeeWell(well).tokens()[1]);
        amountOut = IPintoFeeWell(well).getRemovePairedLiquidityFromProtocolOut(lpAmount);
    }

    function redeemDepositsToPairedToken(
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts,
        uint256 minAmountOut,
        uint256 deadline,
        LibTransfer.To mode
    )
        external
        payable
        fundsSafu
        noSupplyChange
        oneOutFlow(well)
        nonReentrant
        returns (uint256 amountOut)
    {
        return _redeemToPairedToken(well, stems, amounts, minAmountOut, deadline, mode);
    }

    function _redeemToPairedToken(
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts,
        uint256 minAmountOut,
        uint256 deadline,
        LibTransfer.To mode
    ) private returns (uint256 amountOut) {
        require(!s.sys.paused, "Silo redemption: paused");
        if (block.timestamp > deadline) revert SiloRedemptionExpired();
        address account = LibTractor._user();
        uint256 lpAmount = LibSiloRedemption.validateBatch(account, well, stems, amounts);
        LibSilo._mow(account, well);
        _withdrawDeposits(account, well, stems, amounts);
        IERC20 pairedToken;
        (pairedToken, amountOut) = _removePairedLiquidity(well, lpAmount, minAmountOut, deadline);
        LibTransfer.sendToken(pairedToken, amountOut, account, mode);
        emit SiloDepositsRedeemedToPairedToken(
            account,
            well,
            address(pairedToken),
            lpAmount,
            amountOut,
            mode
        );
    }

    function _removePairedLiquidity(
        address well,
        uint256 lpAmount,
        uint256 minAmountOut,
        uint256 deadline
    ) private returns (IERC20 pairedToken, uint256 amountOut) {
        pairedToken = IPintoFeeWell(well).tokens()[1];
        uint256 pairedBefore = pairedToken.balanceOf(address(this));
        uint256 lpBefore = IERC20(well).balanceOf(address(this));
        amountOut = IPintoFeeWell(well).removePairedLiquidityFromProtocol(
            lpAmount,
            minAmountOut,
            deadline
        );
        if (
            pairedToken.balanceOf(address(this)) != pairedBefore + amountOut ||
            IERC20(well).balanceOf(address(this)) + lpAmount != lpBefore ||
            amountOut < minAmountOut
        ) revert SiloRedemptionBalanceMismatch();
        LibSiloRedemption.reconcileExemptMove(well);
    }

    function getSwapPintoDepositsOut(
        address account,
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts
    ) external view returns (address tokenOut, uint256 amountOut) {
        uint256 pintoAmount = LibSiloRedemption.validatePintoBatch(account, well, stems, amounts);
        tokenOut = address(IPintoFeeWell(well).tokens()[1]);
        amountOut = IPintoFeeWell(well).getSwapPintoFromProtocolOut(pintoAmount);
    }

    function swapPintoDeposits(
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts,
        uint256 minAmountOut,
        uint256 deadline,
        LibTransfer.To mode
    )
        external
        payable
        fundsSafu
        noSupplyChange
        oneOutFlow(s.sys.bean)
        nonReentrant
        returns (uint256 amountOut)
    {
        return _swapPintoDeposits(well, stems, amounts, minAmountOut, deadline, mode);
    }

    function _swapPintoDeposits(
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts,
        uint256 minAmountOut,
        uint256 deadline,
        LibTransfer.To mode
    ) private returns (uint256 amountOut) {
        require(!s.sys.paused, "Silo redemption: paused");
        if (block.timestamp > deadline) revert SiloRedemptionExpired();
        address account = LibTractor._user();
        uint256 pintoAmount = LibSiloRedemption.validatePintoBatch(account, well, stems, amounts);
        LibSilo._mow(account, s.sys.bean);
        _withdrawDeposits(account, s.sys.bean, stems, amounts);
        IERC20 pairedToken;
        (pairedToken, amountOut) = _swapPinto(well, pintoAmount, minAmountOut, deadline);
        LibTransfer.sendToken(pairedToken, amountOut, account, mode);
        emit SiloPintoDepositsSwapped(
            account,
            well,
            address(pairedToken),
            pintoAmount,
            amountOut,
            mode
        );
    }

    function _swapPinto(
        address well,
        uint256 amount,
        uint256 minAmountOut,
        uint256 deadline
    ) private returns (IERC20 pairedToken, uint256 amountOut) {
        IERC20 pinto = IERC20(s.sys.bean);
        pairedToken = IPintoFeeWell(well).tokens()[1];
        uint256 pintoBefore = pinto.balanceOf(address(this));
        uint256 pairedBefore = pairedToken.balanceOf(address(this));
        // Authorization is exact, synchronous and cleared, not a reusable exemption balance.
        pinto.forceApprove(well, amount);
        amountOut = IPintoFeeWell(well).swapPintoFromProtocol(amount, minAmountOut, deadline);
        pinto.forceApprove(well, 0);
        if (
            pinto.balanceOf(address(this)) + amount != pintoBefore ||
            pairedToken.balanceOf(address(this)) != pairedBefore + amountOut ||
            amountOut < minAmountOut
        ) revert SiloRedemptionBalanceMismatch();
        LibSiloRedemption.reconcileExemptMove(well);
    }
}
