// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {LibAutoConvertEconomicPolicy as EconomicPolicy} from "./LibAutoConvertEconomicPolicy.sol";

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IWell, Call} from "contracts/interfaces/basin/IWell.sol";
import {IInstantaneousPump} from "contracts/interfaces/basin/pumps/IInstantaneousPump.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {LibAppStorage, AppStorage} from "contracts/libraries/LibAppStorage.sol";
import {AutoConvertWellObservation} from "contracts/beanstalk/storage/System.sol";
import {LibUsdOracle} from "contracts/libraries/Oracle/LibUsdOracle.sol";
import {LibAutoConvert} from "./LibAutoConvert.sol";
import {LibAutoConvertAdmission as Admission} from "./LibAutoConvertAdmission.sol";
import {LibAutoConvertFlowMembership as Membership} from "./LibAutoConvertFlowMembership.sol";
import {LibAutoConvertPools} from "./LibAutoConvertPools.sol";
import {AUTO_CONVERT_MAX_WELLS} from "./AutoConvertConstants.sol";
import {LibAutoConvertFlowStorage as Store} from "./LibAutoConvertFlowStorage.sol";
import {LibAutoConvertFlowPolicy as Policy} from "./LibAutoConvertFlowPolicy.sol";

/// @dev External linked boundary: missing/broken dependencies invalidate coverage. No
/// selector is installed on the Diamond; callers cannot provide measurement validity.
library LibAutoConvertFlowOracle {
    error IncompleteFlowCoverage();

    function attestMembership(address removedWell) external {
        Membership.changing(removedWell);
    }

    /// @dev Close exactly the original basket. Removed members retain their removal meter.
    function closeOpening(
        Store.Snapshot memory opening
    ) external view returns (Store.Snapshot memory out) {
        AppStorage storage a = LibAppStorage.diamondStorage();
        if (!opening.valid || opening.configVersion != a.sys.autoConvert.configVersion)
            revert IncompleteFlowCoverage();
        uint40 openedAt = opening.timestamp;
        out = opening;
        out.season = a.sys.season.current;
        out.timestamp = uint40(block.timestamp);
        for (uint256 i; i < opening.wells.length; ++i) {
            Membership.Removed storage removed = Membership.state().removed[opening.wells[i].well];
            if (removed.opening == openedAt) {
                out.wells[i].cumulative = removed.cumulative;
                out.wells[i].invalidity = removed.invalidity;
            } else {
                (out.wells[i], , ) = _captureWell(opening.wells[i].well, false);
            }
        }
    }

    function requireBasket() internal view {
        _requireBasket(LibAutoConvertPools.get().length);
    }

    function _requireBasket(uint256 count) private pure {
        if (count == 0 || count > AUTO_CONVERT_MAX_WELLS) revert IncompleteFlowCoverage();
    }

    function capture(
        Store.PriceAggregation aggregation
    ) external view returns (Store.Snapshot memory out) {
        AppStorage storage a = LibAppStorage.diamondStorage();
        address[] memory wells = LibAutoConvertPools.get();
        _requireBasket(wells.length);
        if (aggregation == Store.PriceAggregation.Unselected) revert IncompleteFlowCoverage();
        out.season = a.sys.season.current;
        out.configVersion = a.sys.autoConvert.configVersion;
        out.timestamp = uint40(block.timestamp);
        out.wells = new Store.WellReference[](wells.length);
        uint256 totalLiquidity;
        uint256 weightedPrice;
        uint256 highestPrice;
        for (uint256 i; i < wells.length; ++i) {
            (Store.WellReference memory w, uint256 price, uint256 liquidity) = _captureWell(
                wells[i],
                true
            );
            out.wells[i] = w;
            if (liquidity == 0) revert IncompleteFlowCoverage();
            totalLiquidity += liquidity;
            weightedPrice += liquidity * price;
            highestPrice = Math.max(highestPrice, price);
        }
        out.pintoPriceUsd = aggregation == Store.PriceAggregation.Highest
            ? highestPrice
            : weightedPrice / totalLiquidity;
        out.valid = out.pintoPriceUsd != 0;
    }

    /// @dev Optional external boundary keeps a failed policy lookup isolated from Sunrise.
    /// Weather has already classified completed liquidity and active-Field Pod Rate.
    function waitingForCase(uint256 caseId) external view returns (uint256) {
        return EconomicPolicy.waitingForCase(caseId);
    }

    function _captureWell(
        address well,
        bool allowBootstrap
    ) private view returns (Store.WellReference memory w, uint256 price, uint256 liquidity) {
        AppStorage storage a = LibAppStorage.diamondStorage();
        AutoConvertWellObservation storage observation = a.sys.autoConvert.wellObservations[well];
        bool completed = observation.valid &&
            observation.season == a.sys.season.current &&
            observation.configVersion == a.sys.autoConvert.configVersion &&
            observation.timestamp == block.timestamp;
        if (!completed && !(allowBootstrap && Admission.bootstrapActive(well)))
            revert IncompleteFlowCoverage();
        w.well = well;
        w.configuration = LibAutoConvert.configurationHash(well);
        if (w.configuration != a.sys.autoConvert.wellConfigurationHash[well])
            revert IncompleteFlowCoverage();
        IERC20[] memory tokens = IPintoFeeWell(well).tokens();
        if (tokens.length != 2 || address(tokens[0]) != a.sys.bean) revert IncompleteFlowCoverage();
        uint8 decimals = IERC20Metadata(address(tokens[1])).decimals();
        if (decimals > 18) revert IncompleteFlowCoverage();
        w.tokenUnit = 10 ** decimals;
        w.quotePriceUsd = LibUsdOracle.getTokenPrice(address(tokens[1]), 3600);
        uint256 version;
        (version, w.cumulative, w.invalidity) = IPintoFeeWell(well).tradingFlow();
        if (version != 1 || w.quotePriceUsd == 0) revert IncompleteFlowCoverage();
        if (completed) {
            w.completedQuoteReserve = observation.reserve1;
            price = observation.beanUsdPrice;
            // Weight completed legs with the observation's matched-window USD liquidity (18 decimals),
            // leaving `w.quotePriceUsd` independent for opening/closing flow valuation.
            liquidity = observation.usdLiquidity;
        } else {
            // Admission-only valuation for the next opening; never used to close a flow interval.
            (uint256[] memory reserves, uint256 emaPrice) = Admission.ema(well);
            w.completedQuoteReserve = reserves[1];
            price = emaPrice;
            // Scale 6-decimal quote-USD liquidity to 18 decimals so bootstrap and completed legs
            // share identical weighting units (`reserves[1] <= uint128.max`, so `* 1e12` cannot overflow).
            liquidity = Math.mulDiv(reserves[1] * 1e12, w.quotePriceUsd, w.tokenUnit);
        }
        if (price == 0 || liquidity == 0 || w.completedQuoteReserve <= 1)
            revert IncompleteFlowCoverage();
    }

    /// @dev Read EMA reserves and committed meters AFTER automatic Sunrise stages.
    /// Completed reserves/prices are deliberately retained from capture before cache clearing.
    /// Contract with FlowActivation: only valid and per-Well cumulative/invalidity may
    /// change in the returned snapshot. Preserve array shape/order and every other field.
    function open(
        Store.Snapshot memory candidate
    )
        external
        view
        returns (
            Store.Snapshot memory out,
            Policy.OpeningValues memory values,
            uint256 supply,
            uint256 debt
        )
    {
        AppStorage storage a = LibAppStorage.diamondStorage();
        address[] memory wells = LibAutoConvertPools.get();
        _requireBasket(wells.length);
        if (
            candidate.season != a.sys.season.current ||
            candidate.timestamp != block.timestamp ||
            candidate.configVersion != a.sys.autoConvert.configVersion ||
            candidate.wells.length != wells.length
        ) revert IncompleteFlowCoverage();
        out = candidate;
        uint256 emaLiquidity;
        for (uint256 i; i < out.wells.length; ++i) {
            Store.WellReference memory w = out.wells[i];
            if (wells[i] != w.well || LibAutoConvert.configurationHash(w.well) != w.configuration)
                revert IncompleteFlowCoverage();
            (uint256 version, int256 cumulative, uint256 invalidity) = IPintoFeeWell(w.well)
                .tradingFlow();
            // Multi Flow's instantaneous interface supplies geometric EMA reserves.
            // Never substitute spot or completed reserves if the pump read fails.
            Call[] memory pumps = IWell(w.well).pumps();
            if (pumps.length == 0) revert IncompleteFlowCoverage();
            uint256[] memory reserves = IInstantaneousPump(pumps[0].target)
                .readInstantaneousReserves(w.well, pumps[0].data);
            if (
                version != 1 ||
                reserves.length != 2 ||
                reserves[0] <= 1 ||
                reserves[1] <= 1 ||
                reserves[0] > type(uint128).max ||
                reserves[1] > type(uint128).max
            ) revert IncompleteFlowCoverage();
            out.wells[i].cumulative = cumulative;
            out.wells[i].invalidity = invalidity;
            emaLiquidity += Math.mulDiv(reserves[1], w.quotePriceUsd, w.tokenUnit);
        }
        supply = IERC20(a.sys.bean).totalSupply();
        debt = a.sys.fields[0].pods - a.sys.fields[0].harvestable;
        (uint256 liquidityFraction, uint256 supplyFraction, uint256 minimumUsd) = EconomicPolicy
            .flowAllowance();
        values = Policy.openingValues(
            Policy.AllowancePolicy(liquidityFraction, supplyFraction, minimumUsd),
            Policy.OpeningInputs(supply, out.pintoPriceUsd, emaLiquidity, true, out.valid, true)
        );
        out.valid = values.status == Policy.Status.Ready;
    }
}
