// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@beanstalk/wells1.2/lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {LibWellBytes} from "contracts/ecosystem/wells/base/LibWellBytes.sol";

/// @notice Committed trading-flow meter shared by the fee Well implementations.
/// @dev Native quote units with 18 EXTRA decimal places. Keeping fractional native atoms in
/// the signed accumulator avoids charging an entire satoshi for every rounded cbBTC operation.
/// All callers must supply internally captured reserves/supply, never public user arguments.
library PintoWellFlow {
    error InvalidReserves();

    uint256 internal constant PRECISION = 1e18;
    bytes32 internal constant SLOT = bytes32(uint256(keccak256("pinto.well.trading.flow.v1")) - 1);
    bytes32 private constant CONTEXT = keccak256("pinto.well.trading.flow.context.v1");

    /// @dev Captured before any LP mint/burn. A Well's nonReentrant guard covers the
    /// entire begin/commit window, including Pump/token callbacks. Separate Wells have
    /// separate transient storage. Reset metadata for every operation in a Farm.
    function begin(uint256 lpSupply) internal {
        bytes32 slot = CONTEXT;
        assembly {
            tstore(slot, lpSupply)
            tstore(add(slot, 1), 1)
            tstore(add(slot, 2), 0)
        }
    }

    function markProportionalExit() internal {
        bytes32 slot = CONTEXT;
        assembly {
            tstore(add(slot, 2), 1)
        }
    }

    /// @dev Linked-library entrypoint only, never a Well selector. Delegatecall retains
    /// the Well's address, storage, token balances and surrounding reentrancy lock.
    /// The reserve slot and arrays come from the Well's internal accounting path.
    function commitReserves(
        bytes32 reserveSlot,
        IERC20[] memory tokens,
        uint256[] memory reserves,
        uint256 lpSupply
    ) external {
        for (uint256 i; i < reserves.length; ++i) {
            if (reserves[i] > tokens[i].balanceOf(address(this))) revert InvalidReserves();
        }
        // Never create a one-sided-empty state. A legacy one may only drain:
        // its empty reserve stays zero and the other reserve cannot grow.
        if ((reserves[0] == 0) != (reserves[1] == 0)) {
            uint256[] memory previous = LibWellBytes.readUint128(reserveSlot, reserves.length);
            uint256 empty = reserves[0] == 0 ? 0 : 1;
            if (previous[empty] != 0 || reserves[1 - empty] > previous[1 - empty])
                revert InvalidReserves();
        }
        _commit(LibWellBytes.readUint128(reserveSlot, reserves.length)[1], reserves[1], lpSupply);
        LibWellBytes.storeUint128(reserveSlot, reserves);
    }

    function _commit(uint256 q0, uint256 q1, uint256 lp1) private {
        bytes32 slot = CONTEXT;
        uint256 lp0;
        bool present;
        bool proportional;
        assembly {
            lp0 := tload(slot)
            present := tload(add(slot, 1))
            proportional := tload(add(slot, 2))
            tstore(slot, 0)
            tstore(add(slot, 1), 0)
            tstore(add(slot, 2), 0)
        }
        // A future reserve writer that omitted begin cannot manufacture valid coverage.
        if (!present) {
            _invalidate(1);
            return;
        }
        _record(q0, q1, lp0, lp1, proportional);
    }

    struct State {
        int256 cumulative;
        uint256 invalidity;
    }

    /// reason: 1 missing operation context; 2 bootstrap/drain/invalid reserves; 3 signed overflow.
    event PintoTradingFlowInvalidated(uint256 invalidity, uint8 reason);

    function _invalidate(uint8 reason) private {
        uint256 generation = ++state().invalidity;
        emit PintoTradingFlowInvalidated(generation, reason);
    }

    function state() internal pure returns (State storage s) {
        bytes32 slot = SLOT;
        assembly {
            s.slot := slot
        }
    }

    /// @dev Mint = trade then proportional mint; burn = proportional burn then trade.
    /// The supported Well reserve writer bounds reserves to uint128. LP ratios are <=1
    /// in each branch, so neither full-precision product can overflow its uint256 result.
    /// A proportional exit is authenticated by its internal operation type, not caller choice.
    /// Bootstrap/drain invalidate coverage even when the numerical flow would be zero.
    function measure(
        uint256 q0,
        uint256 q1,
        uint256 lp0,
        uint256 lp1,
        bool proportionalExit
    ) internal pure returns (bool valid, int256 flow) {
        if (
            q0 == 0 ||
            q1 == 0 ||
            lp0 == 0 ||
            lp1 == 0 ||
            q0 > type(uint128).max ||
            q1 > type(uint128).max
        ) return (false, 0);
        if (proportionalExit) return (true, 0);
        uint256 ending = lp1 > lp0 ? Math.mulDiv(q1 * PRECISION, lp0, lp1) : q1 * PRECISION;
        uint256 neutral = lp1 > lp0
            ? q0 * PRECISION
            : Math.mulDiv(q0 * PRECISION, lp1, lp0, Math.Rounding.Ceil);
        return (true, int256(ending) - int256(neutral));
    }

    /// @dev External linked-library entrypoint, not a Well selector. Its Solidity delegatecall
    /// guard prevents standalone writes; no public reset/exemption/recording Well API exists.
    /// Missing coverage increments a generation so an interval cannot silently qualify.
    function record(
        uint256 q0,
        uint256 q1,
        uint256 lp0,
        uint256 lp1,
        bool proportionalExit
    ) external {
        _record(q0, q1, lp0, lp1, proportionalExit);
    }

    function _record(uint256 q0, uint256 q1, uint256 lp0, uint256 lp1, bool proportional) private {
        State storage s = state();
        (bool valid, int256 flow) = measure(q0, q1, lp0, lp1, proportional);
        if (!valid) {
            _invalidate(2);
            return;
        }
        if (flow == 0) return;
        int256 previous = s.cumulative;
        int256 next;
        unchecked {
            next = previous + flow;
        }
        if ((flow > 0 && next < previous) || (flow < 0 && next > previous)) {
            // Preserve ordinary trading, but never interpret a wrapped value as real flow.
            _invalidate(3);
            s.cumulative = 0;
        } else {
            s.cumulative = next;
        }
    }
}
