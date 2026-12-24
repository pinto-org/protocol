// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {IWell, Call} from "contracts/interfaces/basin/IWell.sol";
import {IInstantaneousPump} from "contracts/interfaces/basin/pumps/IInstantaneousPump.sol";
import {LibAutoConvertCurve} from "./LibAutoConvertCurve.sol";
import {AUTO_CONVERT_BOOTSTRAP_PERIODS} from "./AutoConvertConstants.sol";

/// @notice Admission-only state. EMA is never published as a completed TWA observation.
library LibAutoConvertAdmission {
    bytes32 private constant SLOT = keccak256("pinto.auto.convert.admission.v1");
    struct Entry {
        uint32 autoConvertCycleId;
        uint40 admittedAt;
        bool bootstrap;
    }
    struct State {
        mapping(address => Entry) wells;
        address mutationWell;
        uint256 minLp;
        uint256 maxLp;
        bool adding;
    }
    error AutoConvertAdmissionRequired();
    error AutoConvertAdmissionInvalid();
    function state() internal pure returns (State storage s) {
        bytes32 slot = SLOT;
        assembly {
            s.slot := slot
        }
    }
    function bootstrapActive(address well) internal view returns (bool) {
        Entry storage e = state().wells[well];
        AppStorage storage s = LibAppStorage.diamondStorage();
        return
            e.bootstrap &&
            e.autoConvertCycleId == s.sys.autoConvert.autoConvertCycleId &&
            block.timestamp <
            uint256(e.admittedAt) + AUTO_CONVERT_BOOTSTRAP_PERIODS * s.sys.season.period;
    }
    function recordCompleted(address well) internal {
        state().wells[well].bootstrap = false;
    }
    function ema(address well) internal view returns (uint256[] memory reserves, uint256 price) {
        Call[] memory pumps = IWell(well).pumps();
        if (pumps.length == 0) revert AutoConvertAdmissionInvalid();
        reserves = IInstantaneousPump(pumps[0].target).readInstantaneousReserves(
            well,
            pumps[0].data
        );
        if (
            reserves.length != 2 ||
            reserves[0] <= 1 ||
            reserves[1] <= 1 ||
            reserves[0] > type(uint128).max ||
            reserves[1] > type(uint128).max
        ) revert AutoConvertAdmissionInvalid();
        price = LibAutoConvertCurve.observationPrice(well, reserves[0], reserves[1], 0);
        if (price == 0) revert AutoConvertAdmissionInvalid();
    }
    function directionBelowPeg(address well) internal view returns (bool) {
        if (!bootstrapActive(well))
            return
                LibAppStorage.diamondStorage().sys.autoConvert.wellObservations[well].twaDeltaB < 0;
        (, uint256 price) = ema(well);
        return price < 1e6;
    }
}
