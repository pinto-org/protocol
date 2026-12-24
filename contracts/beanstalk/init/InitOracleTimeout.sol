/*
 SPDX-License-Identifier: MIT
*/

pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AppStorage} from "contracts/libraries/LibAppStorage.sol";
import {AutoConvert, Implementation} from "contracts/beanstalk/storage/System.sol";
import {IWell} from "contracts/interfaces/basin/IWell.sol";
import {IAutoConvertEvents as Events} from "contracts/interfaces/IAutoConvertEvents.sol";
import {LibAutoConvertFlowStorage} from "contracts/libraries/Convert/LibAutoConvertFlowStorage.sol";

/// @dev Functions that the Diamond has. It may call those of the owner on itself.
interface IOracleSettings {
    function getAutoConvertConfigurationHashes(
        address well
    ) external view returns (bytes32 configuredHash, bytes32 currentHash);

    function updateOracleImplementationForToken(
        address token,
        Implementation memory impl
    ) external payable;

    function getTokenUsdTwap(address token, uint256 lookback) external view returns (uint256);
}

/**
 * @title InitOracleTimeout
 * @notice Changes how old a Chainlink round of a Well's non-Pinto token may be before its price is rejected.
 *
 * Auto Convert compares each Well with the fingerprint of the configuration it was set up with, and the oracle
 * setting of the Well's tokens is a part of that fingerprint. `updateOracleImplementationForToken` alone would
 * therefore stop Auto Convert in every Well. This init changes the setting and records the new fingerprint.
 *
 * Only the age limit changes. The feed and how it is read stay the same, so everything that Auto Convert measured
 * before stays valid: its observations, its trading flow window, Chill Factor and schedule are not written.
 *
 * The old limit is an argument, so the calldata says what is replaced, and the init cannot run twice. To go back,
 * run it again with the two limits swapped.
 * @dev Delegatecalled by the Diamond through `diamondCut`.
 */
contract InitOracleTimeout {
    // The normal period over which a Sunrise averages the price. Longer after a Season was skipped.
    uint256 internal constant LOOKBACK = 3600;

    AppStorage internal s;

    event OracleTimeoutUpdated(address indexed token, uint256 oldTimeout, uint256 newTimeout);

    /**
     * @param well The Well whose non-Pinto token has the price feed.
     * @param oldTimeout The limit that is set now, in seconds.
     * @param newTimeout The limit to set, in seconds.
     */
    function init(address well, uint256 oldTimeout, uint256 newTimeout) external {
        address token = _nonBeanToken(well);
        Implementation memory oracle = s.sys.oracleImplementation[token];
        require(
            oracle.encodeType == bytes1(0x01) &&
                keccak256(oracle.data) == keccak256(abi.encode(oldTimeout)),
            "InitOracleTimeout: unexpected oracle"
        );
        require(newTimeout > 0 && newTimeout != oldTimeout, "InitOracleTimeout: bad timeout");

        bool configured = s.sys.autoConvert.configured;
        bytes32 oldHash;
        if (configured) {
            bytes32 currentHash;
            (oldHash, currentHash) = _hashes(well);
            // Attest the new limit only, not another change that nobody has looked at.
            require(oldHash == currentHash, "InitOracleTimeout: fingerprint already stale");
        }

        oracle.data = abi.encode(newTimeout);
        IOracleSettings(address(this)).updateOracleImplementationForToken(token, oracle);

        // Do not start with a limit that the feed does not meet now.
        require(
            IOracleSettings(address(this)).getTokenUsdTwap(token, 0) > 0 &&
                IOracleSettings(address(this)).getTokenUsdTwap(token, LOOKBACK) > 0,
            "InitOracleTimeout: no price with the new limit"
        );

        if (configured) _recordFingerprint(well, oldHash);
        emit OracleTimeoutUpdated(token, oldTimeout, newTimeout);
    }

    function _recordFingerprint(address well, bytes32 oldHash) internal {
        AutoConvert storage e = s.sys.autoConvert;
        (, bytes32 newHash) = _hashes(well);
        e.wellConfigurationHash[well] = newHash;

        // The trading flow interval that is open now would be dropped, with all the intervals before it, if the
        // Well had another fingerprint at its end than at its start.
        LibAutoConvertFlowStorage.WellReference[] storage wells = LibAutoConvertFlowStorage
            .state()
            .opening
            .wells;
        for (uint256 i; i < wells.length; ++i) {
            if (wells[i].well == well && wells[i].configuration == oldHash) {
                wells[i].configuration = newHash;
            }
        }

        emit Events.AutoConvertWellPolicy(
            e.autoConvertCycleId,
            e.configVersion,
            well,
            e.minLpPerExecution[well],
            e.maxLpPerExecution[well],
            newHash
        );
    }

    function _hashes(address well) internal view returns (bytes32 configured, bytes32 current) {
        return IOracleSettings(address(this)).getAutoConvertConfigurationHashes(well);
    }

    function _nonBeanToken(address well) internal view returns (address) {
        IERC20[] memory tokens = IWell(well).tokens();
        require(
            tokens.length == 2 && address(tokens[0]) == s.sys.bean,
            "InitOracleTimeout: unexpected Well"
        );
        return address(tokens[1]);
    }
}
