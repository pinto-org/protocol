/*
 SPDX-License-Identifier: MIT
*/

pragma solidity ^0.8.20;

import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AppStorage} from "contracts/libraries/LibAppStorage.sol";
import {AutoConvert} from "contracts/beanstalk/storage/System.sol";
import {IAquifer} from "contracts/interfaces/basin/IAquifer.sol";
import {IWell, Call} from "contracts/interfaces/basin/IWell.sol";
import {IWellUpgradeable} from "contracts/interfaces/basin/IWellUpgradeable.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";
import {IMultiFlowPumpWellFunction} from "contracts/interfaces/basin/pumps/IMultiFlowPumpWellFunction.sol";
import {IAutoConvertEvents as Events} from "contracts/interfaces/IAutoConvertEvents.sol";
import {LibAutoConvertPools} from "contracts/libraries/Convert/LibAutoConvertPools.sol";
import {LibWellDeployer} from "contracts/libraries/Basin/LibWellDeployer.sol";

interface ILastCappedReservesPump {
    function readLastCappedReserves(
        address well,
        bytes memory data
    ) external view returns (uint256[] memory);
}

interface IAutoConvertConfigurationHashes {
    function getAutoConvertConfigurationHashes(
        address well
    ) external view returns (bytes32 configuredHash, bytes32 currentHash);
}

/**
 * @title InitPintoPumpRepoint
 * @notice Moves the PINTO:USDC Well (PintoStable2) from MultiFlowPump
 * 0xBA51AAaA66DaB6c236B356ad713f759c206DcB93 to a patched MultiFlowPump.
 *
 * The deployed MultiFlowPump replaces a failed Well Function call with a placeholder (`type(uint128).max` for a
 * reserve at a rate limit) and records it as if it had been observed. PintoStable2 reverts whenever the capped
 * price is outside its lookup table, which for the USDC reserve is always the case while PINTO trades below about
 * $0.117. One large sale followed by a second touch of the Well therefore makes the Pump record 2^128 - 1 USDC,
 * and the Season's deltaB, Soil, Temperature and L2SR are computed from it. The patched Pump records only reserves
 * that the Well Function calculated: when one of the two solves at a rate limit fails it derives that reserve from
 * the curve at the same LP token supply, and when the reserves cannot be calculated at all it records nothing and
 * waits for the next update, whose limit then covers the longer time.
 *
 * This init:
 *   1. requires that the Well's rate (PINTO per USDC, from the Well Function) is inside the bounds given as
 *      arguments, and that the Well Function can calculate the LP token supply and both rates of the reserves;
 *   2. bores a new clone of the Well's current base implementation from the Well's own Aquifer, with the same
 *      tokens, Well Function and Pump data, changing only the Pump address;
 *   3. upgrades the Well proxy to it (the Diamond owns the proxy);
 *   4. syncs the Well so that the new Pump is initialized with the current reserves, then makes the checks of
 *      step 1 again on the reserves the new Pump recorded and on the Well's reserves;
 *   5. deletes the Well's minting-oracle snapshot, which holds cumulative reserves from the old Pump.
 *      The next Sunrise re-initializes the oracle and the Sunrise after it reads the new Pump;
 *   6. if Auto Convert is configured, records the Well's new configuration fingerprint. Auto Convert hashes the
 *      Pump and the Well implementation, and without this step it would treat the Well as tampered with and stop
 *      converting in every Well. The old fingerprint must match right before the change, so that this step
 *      attests the new Pump only. The configuration version is bumped, as un-pausing does, which discards
 *      observations and baselines read from the old Pump. Activation, Chill Factor, launch credit, outflow
 *      pause and trading-flow meters are not written.
 *
 * Why step 1: the new Pump starts, uncapped, at whatever reserves the Well has when the cut executes, and it
 * cannot leave reserves that the Well Function cannot calculate from. The bounds are arguments, so they are part
 * of the calldata the Safe signs. A revert of these checks changes nothing: prepare the cut again at the current
 * price.
 *
 * PINTO:cbETH and PINTO:cbBTC use ConstantProduct2, which has no lookup table, and are not changed.
 * The init reverts unless the Well still uses the old Pump, so it cannot run twice.
 * @dev Delegatecalled by the Diamond through `diamondCut`. `newPump` is an immutable, read from this
 * contract's code, so it is available in the Diamond's context.
 */
contract InitPintoPumpRepoint {
    address internal constant OLD_PUMP = 0xBA51AAaA66DaB6c236B356ad713f759c206DcB93;
    address internal constant PINTO_USDC = 0x3e1133aC082716DDC3114bbEFEeD8B1731eA9cb1;
    bytes32 internal constant SALT = bytes32("pinto-pump-repoint");

    AppStorage internal s;

    /// @notice The patched MultiFlowPump.
    address public immutable newPump;

    event WellPumpRepointed(address indexed well, address implementation, address pump);

    constructor(address _newPump) {
        require(_newPump != OLD_PUMP && _newPump.code.length > 0, "InitPintoPumpRepoint: bad pump");
        newPump = _newPump;
    }

    /**
     * @notice Repoints PINTO:USDC. Reverts unless the Well's rate is inside the bounds (inclusive).
     * @dev The rate is `calcRate(reserves, 0, 1, data)` of the Well Function: the PINTO received for 1 USDC at
     * the margin, before the Well's fee, with 6 decimals (1e6 = 1 PINTO per USDC).
     */
    function init(uint256 minRate, uint256 maxRate) external {
        address well = PINTO_USDC;
        Call memory wellFunction = IWell(well).wellFunction();
        Call[] memory pumps = IWell(well).pumps();
        require(
            pumps.length == 1 && pumps[0].target == OLD_PUMP,
            "InitPintoPumpRepoint: unexpected pump"
        );

        // The reserves the new Pump will start at.
        _requireStartingReserves(IWell(well).getReserves(), wellFunction, minRate, maxRate);

        bool autoConvertConfigured = s.sys.autoConvert.configured;
        if (autoConvertConfigured) {
            (bytes32 configuredHash, bytes32 currentHash) = IAutoConvertConfigurationHashes(
                address(this)
            ).getAutoConvertConfigurationHashes(well);
            require(
                configuredHash == currentHash,
                "InitPintoPumpRepoint: Auto Convert fingerprint already stale"
            );
        }

        address implementation = _upgrade(well, wellFunction, pumps);

        // Initialize the new Pump with the current reserves. Any LP minted for surplus tokens goes to the Diamond.
        IWell(well).sync(address(this), 0);

        // The Well updates its Pump before it syncs, and it ignores a Pump that reverts. Check what the new Pump
        // recorded, and the Well's reserves after the sync, which differ if the Well held surplus tokens.
        try ILastCappedReservesPump(newPump).readLastCappedReserves(well, pumps[0].data) returns (
            uint256[] memory started
        ) {
            _requireStartingReserves(started, wellFunction, minRate, maxRate);
        } catch {
            revert("InitPintoPumpRepoint: pump not initialized");
        }
        _requireStartingReserves(IWell(well).getReserves(), wellFunction, minRate, maxRate);

        // The snapshot holds the old Pump's cumulative reserves; the next capture re-initializes it.
        delete s.sys.wellOracleSnapshots[well];

        if (autoConvertConfigured) _refreshAutoConvert(well);

        emit WellPumpRepointed(well, implementation, newPump);
    }

    /**
     * @dev Bores a clone that differs from the Well's implementation only in its Pump address and upgrades the
     * Well to it. Sets `pumps[0].target` to the new Pump.
     */
    function _upgrade(
        address well,
        Call memory wellFunction,
        Call[] memory pumps
    ) internal returns (address implementation) {
        IERC20[] memory tokens = IWell(well).tokens();
        address aquifer = IWell(well).aquifer();
        // Same base implementation as today.
        address base = IAquifer(aquifer).wellImplementation(
            IPintoFeeWell(well).pintoWellImplementation()
        );
        bytes32 feesBefore = _feeConfiguration(well);

        // Same immutable data as today, except for the Pump address.
        pumps[0].target = newPump;
        (bytes memory immutableData, bytes memory initData) = LibWellDeployer
            .encodeUpgradeableWellDeploymentData(aquifer, tokens, wellFunction, pumps);
        implementation = IAquifer(aquifer).boreWell(base, immutableData, initData, SALT);
        IWellUpgradeable(well).upgradeTo(implementation);

        // The Well must now differ only in its Pump address.
        Call[] memory newPumps = IWell(well).pumps();
        require(
            newPumps.length == 1 &&
                newPumps[0].target == newPump &&
                keccak256(newPumps[0].data) == keccak256(pumps[0].data),
            "InitPintoPumpRepoint: pump mismatch"
        );
        require(
            keccak256(abi.encode(IWell(well).wellFunction())) ==
                keccak256(abi.encode(wellFunction)) &&
                keccak256(abi.encode(IWell(well).tokens())) == keccak256(abi.encode(tokens)) &&
                IWell(well).aquifer() == aquifer &&
                IAquifer(aquifer).wellImplementation(
                    IPintoFeeWell(well).pintoWellImplementation()
                ) ==
                base &&
                _feeConfiguration(well) == feesBefore,
            "InitPintoPumpRepoint: well mismatch"
        );
    }

    function _feeConfiguration(address well) internal view returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    IPintoFeeWell(well).pintoProtocol(),
                    IPintoFeeWell(well).feeSettings(),
                    IPintoFeeWell(well).swapFeeBps()
                )
            );
    }

    /**
     * @dev Records the fingerprint of the Well with its new Pump and discards what was read from the old one.
     */
    function _refreshAutoConvert(address well) internal {
        AutoConvert storage e = s.sys.autoConvert;
        (, bytes32 currentHash) = IAutoConvertConfigurationHashes(address(this))
            .getAutoConvertConfigurationHashes(well);
        e.wellConfigurationHash[well] = currentHash;
        LibAutoConvertPools.invalidate();
        emit Events.AutoConvertWellPolicy(
            e.autoConvertCycleId,
            e.configVersion,
            well,
            e.minLpPerExecution[well],
            e.maxLpPerExecution[well],
            currentHash
        );
    }

    /**
     * @dev Reverts unless both reserves are non-zero (the Pump does not start on a reserve of 0), the Well Function
     * can calculate from `reserves` everything the Pump calculates from its last capped reserves (the LP token
     * supply and the rate, in either direction), and the rate is inside the bounds.
     */
    function _requireStartingReserves(
        uint256[] memory reserves,
        Call memory wellFunction,
        uint256 minRate,
        uint256 maxRate
    ) internal view {
        IMultiFlowPumpWellFunction curve = IMultiFlowPumpWellFunction(wellFunction.target);
        bool solvable = reserves.length == 2 && reserves[0] > 0 && reserves[1] > 0;
        uint256 rate;
        if (solvable) {
            try curve.calcLpTokenSupply(reserves, wellFunction.data) returns (uint256) {} catch {
                solvable = false;
            }
        }
        if (solvable) {
            try curve.calcRate(reserves, 0, 1, wellFunction.data) returns (uint256 _rate) {
                rate = _rate;
            } catch {
                solvable = false;
            }
        }
        if (solvable) {
            try curve.calcRate(reserves, 1, 0, wellFunction.data) returns (uint256) {} catch {
                solvable = false;
            }
        }
        require(
            solvable,
            "InitPintoPumpRepoint: reserves not solvable by the Well Function, re-prepare"
        );
        if (rate < minRate || rate > maxRate) {
            revert(
                string.concat(
                    "InitPintoPumpRepoint: rate ",
                    Strings.toString(rate),
                    " outside bounds [",
                    Strings.toString(minRate),
                    ", ",
                    Strings.toString(maxRate),
                    "], re-prepare"
                )
            );
        }
    }
}
