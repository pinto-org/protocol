// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IMultiFlowPump} from "contracts/interfaces/basin/IMultiFlowPump.sol";
import {Call, IWell} from "contracts/interfaces/basin/IWell.sol";
import {IBeanstalk} from "contracts/interfaces/IBeanstalk.sol";
import {ISiloedPinto} from "contracts/interfaces/ISiloedPinto.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IPriceManipulation} from "contracts/interfaces/IPriceManipulation.sol";
import {LibWell} from "contracts/libraries/Well/LibWell.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @title PriceManipulation
 * @author Beanstalk Farms
 * @notice Contract for checking Well deltaP values
 */
contract PriceManipulation is IPriceManipulation {
    uint256 internal constant PINTO_DECIMALS = 1e6;
    uint256 internal constant SLIPPAGE_PRECISION = 1e18;
    uint256 internal constant MILLION = 1e6;

    // Explicit per-Well gas budget (covers MultiFlowPump, Stable2/CP2 curves, and Chainlink/Uniswap feeds)
    // plus outer reserve for remaining aggregation and sPinto redemption pricing.
    uint256 internal constant WELL_ORACLE_GAS_CAP = 750_000;
    uint256 internal constant OUTER_GAS_RESERVE = 100_000;

    // Morpho defined decimals as 36 + loan decimals (usdc, 6) - collateral decimals (sPinto, 18).
    uint256 public constant PRICE_DECIMALS = 24;

    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant S_PINTO = 0x00b174d66adA7d63789087F50A9b9e0e48446dc1;

    IBeanstalk public immutable protocol;

    constructor(address protocolAddress) {
        protocol = IBeanstalk(protocolAddress);
    }

    /**
     * @notice Query the well to get current and instant asset prices denominated in Pinto. Ensure
     * that the current price is within the % slippage of the instant price.
     * This price is susceptible to manipulation and this is why an additional check to
     * see if the wells instantaneous and current deltaPs are within a 1% margin is implemented.
     * @param well The well to check the prices of.
     * @param slippageRatio The % slippage of the instant price. 18 decimal precision.
     * @return valid Whether the price is valid and within slippage bounds.
     */
    function isValidSlippage(IWell well, uint256 slippageRatio) external returns (bool) {
        Call memory pump = well.pumps()[0];
        Call memory wellFunction = well.wellFunction();

        (, uint256 nonBeanIndex) = protocol.getNonBeanTokenAndIndexFromWell(address(well));
        uint256 beanIndex = nonBeanIndex == 0 ? 1 : 0;

        // Call sync on well to update pump data and avoid stale reserves.
        well.sync(address(protocol), 0);

        // Capped reserves are the current reserves capped with the data from the pump.
        uint256[] memory currentReserves = well.getReserves();

        uint256 currentPintoPerAsset = LibWell.calculateTokenBeanPriceFromReserves(
            address(well),
            beanIndex,
            nonBeanIndex,
            currentReserves,
            wellFunction
        );
        if (currentPintoPerAsset == 0) return false;

        // InstantaneousReserves are exponential moving average (EMA).
        uint256[] memory instantReserves = IMultiFlowPump(pump.target).readInstantaneousReserves(
            address(well),
            pump.data
        );
        uint256 instantPintoPerAsset = LibWell.calculateTokenBeanPriceFromReserves(
            address(well),
            beanIndex,
            nonBeanIndex,
            instantReserves,
            wellFunction
        );
        if (instantPintoPerAsset == 0) return false;

        // Current rate must be within slippage bounds relative to instantaneous rate.
        uint256 lowerLimit = instantPintoPerAsset -
            (slippageRatio * instantPintoPerAsset) /
            SLIPPAGE_PRECISION;
        uint256 upperLimit = instantPintoPerAsset +
            (slippageRatio * instantPintoPerAsset) /
            SLIPPAGE_PRECISION;
        if (currentPintoPerAsset < lowerLimit || currentPintoPerAsset > upperLimit) {
            return false;
        }
        return true;
    }

    /**
     * @notice The EMA USDC price of Pinto.
     * @dev Price is liquidity weighted across all whitelisted wells.
     * @return pintoPerUsdc The price of one pinto in terms of USD. 24 decimals.
     */
    function aggregatePintoPerUsdc() public view returns (uint256 pintoPerUsdc) {
        address[] memory wells = protocol.getWhitelistedWellLpTokens();

        uint256[] memory wellPintoPerUsdc = new uint256[](wells.length); // 6 decimal
        // Total USD value of the well.
        uint256[] memory wellLiquidity = new uint256[](wells.length);
        uint256 totalLiquidity;

        uint256 usdcPerUsd = protocol.getUsdTokenPrice(USDC); // 6 decimal
        require(usdcPerUsd > 0, "Failed to fetch USDC price");

        // Go through each well and collect data.
        for (uint256 i; i < wells.length; i++) {
            (uint256 pintoPerUsdcForWell, uint256 liquidityForWell) = _readWellBounded(
                IWell(wells[i]),
                usdcPerUsd
            );
            if (liquidityForWell == 0) continue;
            wellPintoPerUsdc[i] = pintoPerUsdcForWell;
            wellLiquidity[i] = liquidityForWell;
            totalLiquidity += liquidityForWell;
        }

        require(totalLiquidity > 0, "failed to retrieve reserves");

        for (uint256 i; i < wells.length; i++) {
            if (wellLiquidity[i] == 0) continue;
            pintoPerUsdc += (wellPintoPerUsdc[i] * wellLiquidity[i]) / totalLiquidity; // 24 decimals
        }
    }

    /**
     * @dev Queries a single Well within an explicit gas budget while requiring enough outer gas
     * to forward the full budget (accounting for EIP-150's 63/64 rule) and preserve `OUTER_GAS_RESERVE`.
     * Uses a bounded low-level staticcall (copying at most 64 bytes into scratch space), so that a Well
     * without a usable answer is skipped, while a caller that sends too little gas reverts.
     */
    function _readWellBounded(
        IWell well,
        uint256 usdcPerUsd
    ) private view returns (uint256 pintoPerUsdcForWell, uint256 liquidityForWell) {
        bytes memory input = abi.encodeCall(
            this.getWellPintoPerUsdcAndLiquidity,
            (well, usdcPerUsd)
        );
        // Ensure 63/64 * gasleft() >= WELL_ORACLE_GAS_CAP and at least OUTER_GAS_RESERVE remains
        // even if the subcall consumes its entire budget.
        require(
            gasleft() >= WELL_ORACLE_GAS_CAP + WELL_ORACLE_GAS_CAP / 63 + OUTER_GAS_RESERVE,
            "insufficient gas"
        );
        bool success;
        uint256 retSize;
        uint256 cap = WELL_ORACLE_GAS_CAP;
        assembly ("memory-safe") {
            success := staticcall(cap, address(), add(input, 32), mload(input), 0x00, 0x40)
            retSize := returndatasize()
            if and(success, eq(retSize, 0x40)) {
                pintoPerUsdcForWell := mload(0x00)
                liquidityForWell := mload(0x20)
            }
        }
        if (!success || retSize != 0x40) {
            return (0, 0);
        }
    }

    /**
     * @notice Computes a single Well's EMA Pinto/USDC price and USD liquidity weight.
     * @dev Isolated in an external self-call so any per-Well revert or arithmetic panic
     * (unavailable pumps, zero/degenerate reserves, reverting wellFunction/token/oracle calls)
     * is skipped rather than breaking aggregation across the remaining Wells.
     */
    function getWellPintoPerUsdcAndLiquidity(
        IWell well,
        uint256 usdcPerUsd
    ) external view returns (uint256 pintoPerUsdc, uint256 liquidity) {
        (address token, uint256 nonBeanIndex) = protocol.getNonBeanTokenAndIndexFromWell(
            address(well)
        );

        (uint256 pintoPerToken, uint256 pintoReserve, uint256 nonBeanReserve) = _quotePintoPerToken(
            well,
            nonBeanIndex
        );
        if (pintoPerToken == 0) return (0, 0);

        uint256 tokenPerMillionUsd = protocol.getMillionUsdPrice(token, 0); // decimals match token
        if (tokenPerMillionUsd == 0) return (0, 0);

        uint256 pintoPerMillionUsd = (pintoPerToken * tokenPerMillionUsd) / PINTO_DECIMALS; // decimals match token
        if (pintoPerMillionUsd == 0) return (0, 0);

        uint256 tokenDecimals = IERC20Metadata(token).decimals();
        // Convert both reserves to whole USD. Pinto's six decimals cancel the
        // million-USD quote scale, leaving the paired token's decimal scale.
        liquidity =
            Math.mulDiv(pintoReserve, 10 ** tokenDecimals, pintoPerMillionUsd) +
            Math.mulDiv(nonBeanReserve, MILLION, tokenPerMillionUsd);
        if (liquidity == 0) return (0, 0);

        pintoPerUsdc = (10 ** (PRICE_DECIMALS - tokenDecimals) * pintoPerMillionUsd) / usdcPerUsd; // 24 decimals
    }

    function _quotePintoPerToken(
        IWell well,
        uint256 nonBeanIndex
    ) private view returns (uint256 pintoPerToken, uint256 pintoReserve, uint256 nonBeanReserve) {
        Call[] memory pumps = well.pumps();
        if (pumps.length == 0) return (0, 0, 0);

        uint256[] memory instantReserves = IMultiFlowPump(pumps[0].target)
            .readInstantaneousReserves(address(well), pumps[0].data);
        if (instantReserves.length != 2 || instantReserves[0] == 0 || instantReserves[1] == 0) {
            return (0, 0, 0);
        }

        uint256 beanIndex = nonBeanIndex == 0 ? 1 : 0;
        // The spot quote perturbs the reserve array in memory.
        pintoReserve = instantReserves[beanIndex];
        nonBeanReserve = instantReserves[nonBeanIndex];

        // Calculate the price of the token in terms of Pinto.
        pintoPerToken = LibWell.calculateTokenBeanPriceFromReserves(
            address(well),
            beanIndex,
            nonBeanIndex,
            instantReserves,
            well.wellFunction()
        ); // 6 decimal
    }

    /**
     * @notice The EMA USDC price of sPinto.
     * @dev Price is liquidity weighted across all whitelisted wells.
     * @dev Reference https://docs.morpho.org/morpho/contracts/oracles/
     * @return usdcPerSPinto The price of one sPinto in terms of USDC. 24 decimals.
     */
    function price() public view override returns (uint256 usdcPerSPinto) {
        uint256 pintoPerUsdc = aggregatePintoPerUsdc(); // 24 decimals
        uint256 pintoPerSPinto = ISiloedPinto(S_PINTO).previewRedeem(1e18); // 6 decimal
        usdcPerSPinto = ((10 ** (PRICE_DECIMALS * 2 - 6)) * pintoPerSPinto) / pintoPerUsdc; // 24 decimals
    }
}
