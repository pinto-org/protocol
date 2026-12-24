// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {LibDiamond} from "contracts/libraries/LibDiamond.sol";
import {LibCases} from "contracts/libraries/LibCases.sol";
import {InitPintoFeeWells} from "contracts/beanstalk/init/InitPintoFeeWells.sol";
import {InitOrderedDeposits} from "contracts/beanstalk/init/InitOrderedDeposits.sol";
import {LibSiloRedemption} from "contracts/libraries/Silo/LibSiloRedemption.sol";
import {LibAppStorage, AppStorage} from "contracts/libraries/LibAppStorage.sol";
import {EvaluationParameters} from "contracts/beanstalk/storage/System.sol";
import {AutoConvertBase} from "contracts/beanstalk/facets/silo/abstract/AutoConvertBase.sol";
import {AutoConvertAdminFacet} from "contracts/beanstalk/facets/silo/AutoConvertAdminFacet.sol";
import {IAutoConvert} from "contracts/interfaces/IAutoConvert.sol";
import {LibAutoConvertFlowStorage} from "contracts/libraries/Convert/LibAutoConvertFlowStorage.sol";
import {LibAutoConvertPools} from "contracts/libraries/Convert/LibAutoConvertPools.sol";
import {LibWhitelist} from "contracts/libraries/Silo/LibWhitelist.sol";
import {LibGaugeHelpers} from "contracts/libraries/Gauge/LibGaugeHelpers.sol";
import {LibLpDistributionGauge} from "contracts/libraries/Gauge/LibLpDistributionGauge.sol";
import {GaugeId} from "contracts/beanstalk/storage/System.sol";

/// @notice Compose the existing initializers in one governance diamondCut.
/// @dev Starts the ongoing controller in the release transaction. Backfill and market
/// readiness gate conversion, not observation collection. There is no scheduled end.
/// Any failure rolls back Seed cases, controller setup, Well upgrades, index enablement and the cut.
contract InitAutoConvertRelease is AutoConvertBase {
    struct Startup {
        IAutoConvert.ConfigInput config;
        LibAutoConvertFlowStorage.PriceAggregation flowPriceAggregation;
        uint16 resetBufferBps;
        uint32 resetPauseDurationSunrises;
        address backfillOperator;
    }
    // Fixed ordinary Sunrise incentive, not a spot-price/gas-reimbursement oracle.
    // The existing lateness multiplier is unchanged (maximum 19.788466 Pinto).
    uint256 internal constant SUNRISE_BASE_REWARD = 1_000_000;
    address internal constant PINTO_WSTETH_WELL = 0x3e1155245FF9a6a019Bc35827e801c6ED2CE91b9;
    address internal constant PINTO_CBETH_WELL = 0x3e111115A82dF6190e36ADf0d552880663A4dBF1;

    // Same event as WhitelistFacet's governance parameter update.
    event UpdatedEvaluationParameters(EvaluationParameters);
    event GaugePointChange(uint256 indexed season, address indexed token, uint256 gaugePoints);

    function init(
        address feeInitializer,
        address feeBase,
        address[] calldata feeWells,
        address indexInitializer,
        address[] calldata indexTokens,
        Startup calldata startup
    ) external {
        require(
            feeInitializer != address(0) && indexInitializer != address(0),
            "Missing initializer"
        );
        AppStorage storage s = LibAppStorage.diamondStorage();
        require(!s.sys.autoConvert.configured, "Auto Convert already configured");
        // Facet replacement does not update casesV2 in Diamond storage. Install the
        // price-support policy without resetting the current ratio or its bounds.
        LibCases.setCasesV2();
        _dewhitelistWstEth(s);
        _resetLpGaugePoints(s);
        for (uint256 i; i < feeWells.length; ++i) {
            require(feeWells[i] != PINTO_WSTETH_WELL, "wstETH excluded from release");
        }
        for (uint256 i; i < indexTokens.length; ++i) {
            require(indexTokens[i] != PINTO_WSTETH_WELL, "wstETH excluded from release");
        }
        s.sys.evaluationParameters.baseReward = SUNRISE_BASE_REWARD;
        emit UpdatedEvaluationParameters(s.sys.evaluationParameters);
        LibDiamond.initializeDiamondCut(
            feeInitializer,
            abi.encodeCall(InitPintoFeeWells.init, (feeBase, feeWells))
        );
        LibDiamond.initializeDiamondCut(
            indexInitializer,
            abi.encodeCall(InitOrderedDeposits.init, (indexTokens, startup.backfillOperator))
        );
        // Open redemption immediately using the existing valid Seed rates. Subsequent
        // Sunrises blend post-reset rates into the EMA without an initialization pause.
        LibSiloRedemption.initialize(feeWells);
        // Self-calls use the installed admin validation under Diamond authority.
        // All policy choices are explicit deployment inputs; flow gating is mandatory
        // for this release, with no silently selected price aggregation.
        AutoConvertAdminFacet admin = AutoConvertAdminFacet(address(this));
        admin.configureAutoConvert(startup.config);
        admin.configureAutoConvertResetSettings(
            startup.resetBufferBps,
            startup.resetPauseDurationSunrises
        );
        admin.enableAutoConvertFlow(startup.flowPriceAggregation);
        address[] memory wells = LibAutoConvertPools.get();
        for (uint256 i; i < wells.length; ++i) {
            require(s.sys.orderedDeposits[wells[i]].enabled, "Missing deposit index");
        }
        // One-time launch policy: leave 24 qualifying observations after the real
        // 24-hour flow warmup. The completed case at the first baseline sets the credit.
        // The configured guard above and one-way flow enable prevent replaying this grant.
        LibAutoConvertFlowStorage.state().launchCreditPending = true;
        _activate(s.sys.autoConvert, s.sys.season.current);
    }

    function _resetLpGaugePoints(AppStorage storage s) private {
        address[] memory wells = LibAutoConvertPools.get();
        require(wells.length != 0, "Missing LP gauge recipients");
        uint256 total = s.sys.seedGauge.maxTotalGaugePoints;
        require(total >= wells.length, "Insufficient LP gauge points");
        uint256 share = total / wells.length;
        uint256 remainder = total % wells.length;
        // Restoring cbETH's target alone leaves its zero points unchanged inside
        // the adaptive gauge's deadband. Reset once; subsequent Sunrises adapt normally.
        for (uint256 i; i < wells.length; ++i) {
            uint256 points = share + (i < remainder ? 1 : 0);
            // Each allocation is bounded by the uint128 total. Preserve the exact
            // total by assigning the sub-point remainder in whitelist order.
            s.sys.silo.assetSettings[wells[i]].gaugePoints = uint128(points);
            emit GaugePointChange(s.sys.season.current, wells[i], points);
        }
    }

    function _dewhitelistWstEth(AppStorage storage s) private {
        // Stop PI-14 even if governance already removed wstETH. Standard
        // de-whitelisting does not stop this gauge from shifting allocation.
        bytes memory data = LibGaugeHelpers.getGaugeData(GaugeId.LP_DISTRIBUTION);
        if (data.length != 0) {
            LibLpDistributionGauge.LpDistributionGaugeData memory distribution = abi.decode(
                data,
                (LibLpDistributionGauge.LpDistributionGaugeData)
            );
            distribution.enabled = false;
            LibGaugeHelpers.updateGaugeData(GaugeId.LP_DISTRIBUTION, abi.encode(distribution));
        }
        if (!LibAutoConvertPools.contains(PINTO_WSTETH_WELL)) return;
        require(
            LibAutoConvertPools.contains(PINTO_CBETH_WELL),
            "Missing cbETH allocation recipient"
        );

        // PI-14 moved allocation from cbETH to wstETH. Return the weight already
        // moved, including a partially completed migration, before clearing it.
        uint64 allocation = s.sys.silo.assetSettings[PINTO_CBETH_WELL].optimalPercentDepositedBdv +
            s.sys.silo.assetSettings[PINTO_WSTETH_WELL].optimalPercentDepositedBdv;
        LibWhitelist.updateOptimalPercentDepositedBdvForToken(PINTO_CBETH_WELL, allocation);
        // LibWhitelist preserves the previous-Season rate across repeated changes,
        // including any rate update already performed by this Season's Sunrise.
        LibWhitelist.dewhitelistToken(PINTO_WSTETH_WELL);
    }
}
