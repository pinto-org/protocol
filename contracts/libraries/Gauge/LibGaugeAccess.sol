// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {Gauge} from "contracts/beanstalk/storage/System.sol";

/// @notice One-use permission for the scheduled, state-changing LP gauge callback.
library LibGaugeAccess {
    bytes32 private constant AUTH = keccak256("pinto.lp.distribution.sunrise.authorization");
    bytes4 internal constant LP_DISTRIBUTION =
        bytes4(keccak256("lpDistributionUpdateGauge(bytes,bytes,bytes)"));

    error LpDistributionSunriseOnly();

    /// @dev Linked to keep SeasonFacet within EIP-170. The only production caller
    /// is SeasonFacet.stepGauges -> LibGaugeHelpers.engage -> callGaugeId.
    /// A Solidity library call uses DELEGATECALL, preserving Diamond storage/context.
    function getStatefulGaugeResult(
        Gauge memory g,
        bytes memory systemData
    ) external returns (bytes memory, bytes memory) {
        if (g.selector == bytes4(0)) return (g.value, g.data);
        if (g.target == address(0)) g.target = address(this);
        bytes memory callData = abi.encodeWithSelector(g.selector, g.value, systemData, g.data);
        authorize(g.target, g.selector);
        (bool success, bytes memory returnData) = g.target.call(callData);
        // A reverted child rolls back consumption, so clear before fail-open handling.
        clear();
        if (!success) return (g.value, g.data);
        return abi.decode(returnData, (bytes, bytes));
    }

    function authorize(address target, bytes4 selector) private {
        bytes32 slot = AUTH;
        bool authorized = target == address(this) && selector == LP_DISTRIBUTION;
        assembly {
            tstore(slot, authorized)
        }
    }

    function clear() internal {
        bytes32 slot = AUTH;
        assembly {
            tstore(slot, 0)
        }
    }

    function consume() internal {
        bytes32 slot = AUTH;
        uint256 authorized;
        assembly {
            authorized := tload(slot)
        }
        if (msg.sender != address(this) || authorized != 1) revert LpDistributionSunriseOnly();
        // Consume before any configured delta implementation can call back.
        clear();
    }
}
