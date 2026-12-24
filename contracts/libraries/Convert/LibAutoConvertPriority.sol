// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {IAutoConvertEvents as Events} from "contracts/interfaces/IAutoConvertEvents.sol";

import {LibAutoConvertPools} from "contracts/libraries/Convert/LibAutoConvertPools.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {AutoConvert, AutoConvertCursor, OrderedDepositList, OrderedDepositNode} from "contracts/beanstalk/storage/System.sol";
import {LibBytes} from "contracts/libraries/LibBytes.sol";
import {LibAutoConvertSchedule} from "contracts/libraries/Convert/LibAutoConvertSchedule.sol";
import {LibGerminate} from "contracts/libraries/Silo/LibGerminate.sol";
import {LibOrderedDepositCoverage} from "contracts/libraries/Silo/LibOrderedDepositCoverage.sol";
import {LibOrderedDepositMigration} from "contracts/libraries/Silo/LibOrderedDepositMigration.sol";
import {IAutoConvert} from "contracts/interfaces/IAutoConvert.sol";
import {AUTO_CONVERT_AUTOMATIC_SCAN_STEPS, AUTO_CONVERT_CATCHUP_UNITS_PER_SOPPABLE_WELL} from "contracts/libraries/Convert/AutoConvertConstants.sol";
import {LibWhitelistedTokens} from "contracts/libraries/Silo/LibWhitelistedTokens.sol";

/// @notice Live, universal Silo LP selection. No root, imported roster or membership cap.
/// @dev Each cursor certifies that the prefix before it contained no eligible deposit.
/// Only bounded scans advance it. Hooks rewind to newly eligible crates (not the head),
/// repair deleted IDs, and schedule wakeups for germination. Dust is not
/// rescanned each hour. Keepers can persist maintenance independently of a failed convert.
library LibAutoConvertPriority {
    uint256 internal constant MAX_SCAN = 64;
    error AutoConvertIncompleteIndex(address well);
    error AutoConvertPriorityScanRequired(address well);
    error AutoConvertInvalidScan();
    error AutoConvertPriorityViolation(
        address well,
        address expectedAccount,
        int96 expectedStem,
        uint256 expectedAmount
    );

    struct AutomaticScan {
        AutoConvertCursor cursor;
        bool reverse;
        uint256 scanned;
    }

    /// @dev Call-local policy; maturity is loaded only for a wake or a non-dust, nonzero-BDV node.
    /// Never retain this context over a floor transition or a state-changing withdrawal.
    struct EligibilityContext {
        uint256 floor;
        int96 matureStem;
        bool maturityLoaded;
    }

    function complete(address well) internal view returns (bool) {
        return LibOrderedDepositCoverage.complete(well) && LibOrderedDepositMigration.ready(well);
    }

    function requireComplete() external view {
        address[] memory poolAddresses = LibAutoConvertPools.get();
        for (uint256 i; i < poolAddresses.length; ++i) {
            if (!complete(poolAddresses[i])) revert AutoConvertIncompleteIndex(poolAddresses[i]);
        }
    }

    /// @notice Compare Pinto's live Seed rate with the input LP's rate independently for each Well.
    function direction(
        address well
    ) internal view returns (bool newestFirst, uint40 pintoRate, uint40 lpRate) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        pintoRate = s.sys.silo.assetSettings[s.sys.bean].stalkEarnedPerSeason;
        lpRate = s.sys.silo.assetSettings[well].stalkEarnedPerSeason;
        newestFirst = pintoRate >= lpRate;
    }

    /// @notice Bounded preview from the certified cursor, never a caller-chosen prefix.
    function preview(
        address well
    ) external view returns (IAutoConvert.PositionRequest memory p, bool ready, bytes32 nextNode) {
        _check(well);
        EligibilityContext memory context = _context(well);
        if (context.floor == 0) return (p, false, bytes32(0));
        (bool reverse, , ) = direction(well);
        AutoConvertCursor memory c = _cursor(well, reverse, context);
        (p, ready) = _scan(well, reverse, c, MAX_SCAN, true, context);
        return (p, ready, c.next);
    }

    function advance(
        address well,
        uint256 limit
    ) external returns (IAutoConvert.PositionRequest memory p, bool ready) {
        (p, ready) = _advance(well, limit, true);
        // One summary per maintenance call, never per scanned/debited deposit.
        (bool reverse, , ) = direction(well);
        AppStorage storage s = LibAppStorage.diamondStorage();
        emit Events.AutoConvertPriorityProgress(
            s.sys.autoConvert.autoConvertCycleId,
            well,
            reverse,
            s
            .sys
            .autoConvertCycles[s.sys.autoConvert.autoConvertCycleId]
            .cursors[well][reverse ? 1 : 0].next,
            p.account,
            p.stem,
            p.amount,
            ready
        );
    }

    /// @dev Execution needs the certified head, not another full lookahead window
    /// after EACH withdrawal. Eager refill can scan 16*64 irrelevant trailing dust
    /// nodes in one transaction. Separate maintenance still prepares the whole queue.
    function advanceForExecution(
        address well
    ) external returns (IAutoConvert.PositionRequest memory p, bool ready) {
        return _advance(well, MAX_SCAN, false);
    }

    /// @dev Resume one Well's bounded scan while other Wells take their turns.
    /// The memory cursor and cumulative scan count prevent restarting the eight-new-node
    /// allowance on every projected-price selection. This never persists maintenance.
    function selectNextForAutomatic(
        address well,
        uint256 wanted,
        AutomaticScan memory scan
    )
        external
        view
        returns (IAutoConvert.PositionRequest memory p, AutomaticScan memory, bool catchup)
    {
        _check(well);
        EligibilityContext memory context = _context(well);
        if (!scan.cursor.initialized) {
            (scan.reverse, , ) = direction(well);
            scan.cursor = _cursor(well, scan.reverse, context);
        }
        p = _nextAutomaticPosition(well, wanted, scan, context);
        return (p, scan, p.amount != 0 && needsFloodCatchup(p.account));
    }

    function _nextAutomaticPosition(
        address well,
        uint256 wanted,
        AutomaticScan memory scan,
        EligibilityContext memory context
    ) private view returns (IAutoConvert.PositionRequest memory p) {
        OrderedDepositList storage list = LibAppStorage.diamondStorage().sys.orderedDeposits[well];
        while (true) {
            bytes32 id = _nextAutomatic(list, scan);
            if (id == bytes32(0)) return p;
            OrderedDepositNode storage node = list.nodes[id];
            (uint256 amount, ) = _capacity(well, node.account, node.stem, context);
            if (amount == 0) continue;
            return
                IAutoConvert.PositionRequest(
                    node.account,
                    well,
                    node.stem,
                    Math.min(amount, wanted)
                );
        }
    }

    /// @notice Extra units for an owner catching up on current/former Soppable Wells.
    function catchupExtraUnits() external view returns (uint256) {
        return
            LibWhitelistedTokens.getSoppableWellLpTokens().length *
            AUTO_CONVERT_CATCHUP_UNITS_PER_SOPPABLE_WELL;
    }

    /// @dev True when mowing `account` writes fresh per-Well Flood or rain state: a Flood or the
    /// current rain began after its last update (LibSilo._mow, LibFlood.handleRainAndSops).
    /// Counting a repeat owner more than once only makes the window more conservative.
    function needsFloodCatchup(address account) internal view returns (bool) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint32 lastUpdate = s.accts[account].lastUpdate;
        return
            s.sys.season.lastSopSeason > lastUpdate ||
            (s.sys.season.raining && s.sys.season.rainStart > lastUpdate);
    }

    /// @notice Prove the entire currently eligible inventory, using the authenticated
    /// skipped prefix and a bounded live scan. A slot/scan boundary is never exhaustion.
    /// Stop early when inventory exceeds the amount the market can consume anyway.
    function inventory(
        address well,
        uint256 limit
    ) external view returns (uint256 amount, bool fullyScanned) {
        if (!complete(well)) return (0, false);
        EligibilityContext memory context = _context(well);
        if (context.floor == 0) return (0, false);
        AutomaticScan memory a;
        (a.reverse, , ) = direction(well);
        a.cursor = _cursor(well, a.reverse, context); // Reopens matured deposits.
        OrderedDepositList storage l = LibAppStorage.diamondStorage().sys.orderedDeposits[well];
        while (true) {
            bytes32 id = _nextAutomatic(l, a);
            if (id == bytes32(0)) {
                return (amount, a.cursor.next == bytes32(0) && a.cursor.queuedCount == 0);
            }
            OrderedDepositNode storage n = l.nodes[id];
            (uint256 available, ) = _capacity(well, n.account, n.stem, context);
            amount += available;
            if (amount > limit) return (amount, false);
        }
    }

    function _nextAutomatic(
        OrderedDepositList storage l,
        AutomaticScan memory a
    ) private view returns (bytes32 id) {
        bytes32 queued = a.cursor.queuedCount == 0 ? bytes32(0) : a.cursor.queued[0];
        id = _earlier(l, a.cursor.next, queued, a.reverse);
        if (id == bytes32(0)) return id;
        if (id == queued) {
            _removeQueued(a.cursor, 0);
            if (id == a.cursor.next) {
                a.cursor.next = a.reverse ? l.nodes[id].previous : l.nodes[id].next;
            }
            return id;
        }
        if (a.scanned == AUTO_CONVERT_AUTOMATIC_SCAN_STEPS) return bytes32(0);
        ++a.scanned;
        a.cursor.next = a.reverse ? l.nodes[id].previous : l.nodes[id].next;
    }

    /// @dev Validate public maintenance before optional boundary quotes can defer work.
    function validateAdvance(address well, uint256 limit) internal view {
        _check(well);
        if (limit == 0 || limit > MAX_SCAN) revert AutoConvertInvalidScan();
    }

    function _advance(
        address well,
        uint256 limit,
        bool lookahead
    ) private returns (IAutoConvert.PositionRequest memory p, bool ready) {
        validateAdvance(well, limit);
        // An unavailable policy cannot certify skipped inventory or release a cycle floor.
        if (LibAutoConvertSchedule.positionFloor(well) == 0) return (p, false);
        (bool reverse, , ) = direction(well);
        LibAutoConvertSchedule.beginPositionFloorPass(well, lookahead);
        // beginPositionFloorPass may publish a staged policy; read only after it completes.
        EligibilityContext memory context = _context(well);
        AutoConvertCursor memory c = _cursor(well, reverse, context);
        (p, ready) = _scan(well, reverse, c, limit, lookahead, context);
        AppStorage storage s = LibAppStorage.diamondStorage();
        _storeCursor(
            s.sys.autoConvertCycles[s.sys.autoConvert.autoConvertCycleId].cursors[well][
                reverse ? 1 : 0
            ],
            c
        );
        LibAutoConvertSchedule.finishPositionFloorPass(well, c.next == bytes32(0));
        // A finished scan with nothing queued certifies the whole list ineligible at this floor.
        // Wakeups are ignored: a pending crate is still admitted at the lower floor, and waiting
        // for it would let one perpetually refreshed crate hold the floor up.
        if (
            lookahead &&
            c.next == bytes32(0) &&
            c.queuedCount == 0 &&
            !LibAutoConvertSchedule.state().floorPasses[well].pending &&
            LibAutoConvertSchedule.releasePositionFloor(well)
        ) {
            (p, ready) = _advance(well, limit, true);
        }
    }

    function _check(address well) private view {
        AutoConvert storage e = LibAppStorage.diamondStorage().sys.autoConvert;
        // Whitelist mutation clears the changed Well and advances this version.
        // A current policy therefore also proves live membership without re-scanning
        // the whitelist for every selected deposit.
        if (!e.active || e.configuredWellVersion[well] != e.configVersion) {
            revert AutoConvertInvalidScan();
        }
        if (!complete(well)) revert AutoConvertIncompleteIndex(well);
    }

    /// @dev The queue is a dense prefix. Avoid touching cold, unused slots on every
    /// Sunrise. Clear any removed suffix, including after a floor-induced rewind.
    function _storeCursor(AutoConvertCursor storage dst, AutoConvertCursor memory c) private {
        dst.initialized = c.initialized;
        dst.next = c.next;
        dst.germinatingWake = c.germinatingWake;
        dst.matureStem = c.matureStem;
        uint256 oldCount = dst.queuedCount;
        dst.queuedCount = c.queuedCount;
        for (uint256 i; i < c.queuedCount; ++i) dst.queued[i] = c.queued[i];
        for (uint256 i = c.queuedCount; i < oldCount; ++i) delete dst.queued[i];
    }

    function _cursor(
        address well,
        bool reverse,
        EligibilityContext memory context
    ) private view returns (AutoConvertCursor memory c) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        AutoConvertCursor storage src = s
            .sys
            .autoConvertCycles[s.sys.autoConvert.autoConvertCycleId]
            .cursors[well][reverse ? 1 : 0];
        OrderedDepositList storage l = s.sys.orderedDeposits[well];
        c.initialized = true;
        if (!src.initialized) {
            // A schedule floor decrease rewinds by clearing only this flag; stored
            // wakeups and queue entries certified under the higher floor are stale.
            c.next = reverse ? l.tail : l.head;
            return c;
        }
        c.next = src.next;
        c.germinatingWake = src.germinatingWake;
        c.matureStem = src.matureStem;
        c.queuedCount = src.queuedCount;
        for (uint256 i; i < c.queuedCount; ++i) c.queued[i] = src.queued[i];
        if (c.germinatingWake != bytes32(0) && _matureStem(well, context) != c.matureStem) {
            c.next = _earlier(l, c.next, c.germinatingWake, reverse);
            c.germinatingWake = bytes32(0);
        }
    }

    function _scan(
        address well,
        bool reverse,
        AutoConvertCursor memory c,
        uint256 limit,
        bool lookahead,
        EligibilityContext memory context
    ) private view returns (IAutoConvert.PositionRequest memory p, bool ready) {
        OrderedDepositList storage l = LibAppStorage.diamondStorage().sys.orderedDeposits[well];
        p.amount = _revalidate(well, c, reverse, lookahead, context);
        for (
            uint256 i;
            _needsScan(l, c, reverse) &&
                i < limit &&
                (lookahead ||
                    c.queuedCount == 0 ||
                    _earlier(l, c.next, c.queued[0], reverse) != c.queued[0]);
            ++i
        ) {
            uint256 newHeadAmount = _scanStep(well, reverse, c, context, lookahead);
            if (newHeadAmount != 0) p.amount = newHeadAmount;
        }
        ready = !_needsScan(l, c, reverse);
        // An unresolved wakeup may precede every cached candidate. Never return a
        // candidate until its entire preceding prefix has been certified again.
        if (c.queuedCount != 0 && _earlier(l, c.next, c.queued[0], reverse) == c.queued[0]) {
            OrderedDepositNode storage n = l.nodes[c.queued[0]];
            p = IAutoConvert.PositionRequest(n.account, well, n.stem, p.amount);
        } else {
            p.amount = 0;
        }
    }

    /// @return headAmount Nonzero only when this node becomes (or already is) the queue head.
    function _scanStep(
        address well,
        bool reverse,
        AutoConvertCursor memory c,
        EligibilityContext memory context,
        bool lookahead
    ) private view returns (uint256 headAmount) {
        OrderedDepositList storage l = LibAppStorage.diamondStorage().sys.orderedDeposits[well];
        OrderedDepositNode storage n = l.nodes[c.next];
        // Lookahead revalidated every remaining queued node above. A rewound frontier
        // may cross them again; still consume its scan step and advance exactly once.
        // Execution validates only its head, so never use this shortcut there.
        if (lookahead) {
            for (uint256 i; i < c.queuedCount; ++i) {
                if (c.queued[i] == c.next) {
                    c.next = reverse ? n.previous : n.next;
                    return 0;
                }
            }
        }
        (uint256 amount, bool germinating) = _capacity(well, n.account, n.stem, context);
        bytes32 dropped;
        if (amount != 0) {
            dropped = _enqueue(l, c, c.next, reverse);
            if (c.queued[0] == c.next) headAmount = amount;
        } else if (germinating) {
            _schedule(l, c, c.next, reverse, context.matureStem);
        }
        c.next = reverse ? n.previous : n.next;
        c.next = _earlier(l, c.next, dropped, reverse);
    }

    function _revalidate(
        address well,
        AutoConvertCursor memory c,
        bool reverse,
        bool lookahead,
        EligibilityContext memory context
    ) private view returns (uint256 headAmount) {
        OrderedDepositList storage l = LibAppStorage.diamondStorage().sys.orderedDeposits[well];
        // Revalidate the bounded queue against live eligible balances.
        for (uint256 i; i < c.queuedCount; ) {
            OrderedDepositNode storage n = l.nodes[c.queued[i]];
            (uint256 amount, bool germinating) = _capacity(well, n.account, n.stem, context);
            if (amount == 0) {
                if (germinating) _schedule(l, c, c.queued[i], reverse, context.matureStem);
                _removeQueued(c, i);
            } else {
                if (i == 0) headAmount = amount;
                // Execution needs the first live candidate. Maintenance/preview still
                // validate the whole queue; later execution calls validate their own head.
                if (!lookahead) break;
                ++i;
            }
        }
    }

    function _needsScan(
        OrderedDepositList storage l,
        AutoConvertCursor memory c,
        bool reverse
    ) private view returns (bool) {
        if (c.next == bytes32(0)) return false;
        if (c.queuedCount < 16) return true;
        bytes32 last = c.queued[15];
        return c.next != last && _earlier(l, c.next, last, reverse) == c.next;
    }

    function _enqueue(
        OrderedDepositList storage l,
        AutoConvertCursor memory c,
        bytes32 id,
        bool reverse
    ) private view returns (bytes32 dropped) {
        uint256 i;
        for (; i < c.queuedCount; ++i) {
            if (c.queued[i] == id) return bytes32(0);
            if (_earlier(l, id, c.queued[i], reverse) == id) break;
        }
        if (i == 16) return id;
        if (c.queuedCount == 16) dropped = c.queued[15];
        else ++c.queuedCount;
        for (uint256 j = c.queuedCount - 1; j > i; --j) {
            c.queued[j] = c.queued[j - 1];
        }
        c.queued[i] = id;
    }

    function _removeQueued(AutoConvertCursor memory c, uint256 i) private pure {
        --c.queuedCount;
        for (; i < c.queuedCount; ++i) {
            c.queued[i] = c.queued[i + 1];
        }
        c.queued[c.queuedCount] = bytes32(0);
    }

    function _context(address well) private view returns (EligibilityContext memory context) {
        context.floor = LibAutoConvertSchedule.positionFloor(well);
    }

    function _matureStem(
        address well,
        EligibilityContext memory context
    ) private view returns (int96) {
        if (!context.maturityLoaded) {
            context.matureStem = LibGerminate.getHighestNonGerminatingStem(well);
            context.maturityLoaded = true;
        }
        return context.matureStem;
    }

    function capacity(
        address well,
        address account,
        int96 stem
    ) internal view returns (uint256 amount, uint40 unlockAt, bool germinating) {
        (amount, germinating) = _capacity(well, account, stem, _context(well));
        unlockAt = 0; // Retained return shape; there is no timestamp-based input delay.
    }

    function _capacity(
        address well,
        address account,
        int96 stem,
        EligibilityContext memory context
    ) private view returns (uint256 amount, bool germinating) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint256 id = LibBytes.packAddressAndStem(well, stem);
        amount = s.accts[account].deposits[id].amount;
        uint256 bdv = s.accts[account].deposits[id].bdv;
        if (context.floor == 0 || amount < context.floor || bdv == 0) return (0, false);
        germinating = stem > _matureStem(well, context);
        if (germinating) amount = 0;
    }

    /// @dev AFTER authoritative amount/BDV changes, including amount-zero BDV updates.
    function onChange(address account, address well, int96 stem) external {
        AppStorage storage s = LibAppStorage.diamondStorage();
        AutoConvert storage e = s.sys.autoConvert;
        if (!e.active || e.configuredWellVersion[well] != e.configVersion) return;
        bytes32 id = keccak256(abi.encode(account, well, stem));
        OrderedDepositNode storage n = s.sys.orderedDeposits[well].nodes[id];
        if (n.account == address(0)) return;
        AutoConvertCursor[2] storage cursors = s
            .sys
            .autoConvertCycles[e.autoConvertCycleId]
            .cursors[well];
        if (!cursors[0].initialized && !cursors[1].initialized) return;
        EligibilityContext memory context = _context(well);
        (uint256 amount, bool germinating) = _capacity(well, n.account, n.stem, context);
        _changed(well, id, false, amount, germinating, context);
        _changed(well, id, true, amount, germinating, context);
    }

    function _changed(
        address well,
        bytes32 id,
        bool reverse,
        uint256 amount,
        bool germinating,
        EligibilityContext memory context
    ) private {
        AppStorage storage s = LibAppStorage.diamondStorage();
        AutoConvertCursor storage c = s
            .sys
            .autoConvertCycles[s.sys.autoConvert.autoConvertCycleId]
            .cursors[well][reverse ? 1 : 0];
        if (!c.initialized) return;
        OrderedDepositList storage l = s.sys.orderedDeposits[well];
        // Top-ups to a queued crate preserve its certified dust gap. At an unavailable
        // floor, conservatively wake the exact ID without normalizing the stored cursor.
        if (amount != 0 || context.floor == 0) {
            for (uint256 i; i < c.queuedCount; ++i) {
                if (c.queued[i] == id) return;
            }
            c.next = _earlier(l, c.next, id, reverse);
        } else if (germinating) {
            if (c.germinatingWake == bytes32(0)) c.matureStem = context.matureStem;
            c.germinatingWake = _earlier(l, c.germinatingWake, id, reverse);
        }
    }

    /// @dev BEFORE deleting a live ordered-list node; never retain a reused node ID.
    function onDelete(address well, bytes32 id) external {
        AppStorage storage s = LibAppStorage.diamondStorage();
        AutoConvert storage e = s.sys.autoConvert;
        if (!e.active || e.configuredWellVersion[well] != e.configVersion) return;
        OrderedDepositNode storage n = s.sys.orderedDeposits[well].nodes[id];
        for (uint256 i; i < 2; ++i) {
            AutoConvertCursor storage c = s.sys.autoConvertCycles[e.autoConvertCycleId].cursors[
                well
            ][i];
            bytes32 successor = i == 1 ? n.previous : n.next;
            if (c.next == id) c.next = successor;
            if (c.germinatingWake == id) c.germinatingWake = successor;
            for (uint256 j; j < c.queuedCount; ++j) {
                if (c.queued[j] != id) continue;
                --c.queuedCount;
                for (; j < c.queuedCount; ++j) {
                    c.queued[j] = c.queued[j + 1];
                }
                c.queued[c.queuedCount] = bytes32(0);
                break;
            }
        }
    }

    function _schedule(
        OrderedDepositList storage l,
        AutoConvertCursor memory c,
        bytes32 id,
        bool reverse,
        int96 matureStem
    ) private view {
        if (c.germinatingWake == bytes32(0)) c.matureStem = matureStem;
        c.germinatingWake = _earlier(l, c.germinatingWake, id, reverse);
    }

    function _earlier(
        OrderedDepositList storage l,
        bytes32 a,
        bytes32 b,
        bool reverse
    ) private view returns (bytes32) {
        if (a == bytes32(0)) return b;
        if (b == bytes32(0)) return a;
        OrderedDepositNode storage x = l.nodes[a];
        OrderedDepositNode storage y = l.nodes[b];
        // Must exactly match DLL traversal, including equal-stem insertion order.
        // This also merges the cached queue with a scan frontier; it is not just a
        // fairness tie-break. Waking at a bucket endpoint would rescan arbitrarily
        // long same-stem dust prefixes instead of resuming at the changed crate.
        bool before = x.stem < y.stem || (x.stem == y.stem && x.sequence < y.sequence);
        return before != reverse ? a : b;
    }
}
