// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {AppStorage, LibAppStorage} from "contracts/libraries/LibAppStorage.sol";
import {OrderedDepositList, OrderedDepositNode, OrderedDepositBucket} from "contracts/beanstalk/storage/System.sol";
import {LibStemBitmap} from "contracts/libraries/Silo/LibStemBitmap.sol";
import {LibOrderedDepositCoverage} from "contracts/libraries/Silo/LibOrderedDepositCoverage.sol";
import {LibOrderedDepositMigration} from "contracts/libraries/Silo/LibOrderedDepositMigration.sol";
import {LibBytes} from "contracts/libraries/LibBytes.sol";
import {IOrderedDeposits} from "contracts/interfaces/IOrderedDeposits.sol";
import {LibAutoConvertPriority} from "contracts/libraries/Convert/LibAutoConvertPriority.sol";

/**
 * @notice Real Silo crates ordered by exact signed stem, then insertion sequence.
 * @dev Amount/BDV remain authoritative in Account.deposits. Node IDs are stable across
 * other insertions/removals, but are reused if the same account/token/stem is recreated.
 * Equal-stem inserts append to their bucket. New stems use a fixed-depth bitmap;
 * no caller hints, address ordering, or list-length-dependent search is required.
 */
library LibOrderedDeposits {
    uint256 internal constant MAX_BATCH = 32;
    uint256 internal constant MAX_PAGE = 64;

    error OrderedDepositsDisabled(address token);
    error OrderedDepositsInvalidDeposit();
    error OrderedDepositsLegacyIndex(address token);
    error OrderedDepositsInvalidLimit();
    error OrderedDepositsUnknownNode(address token, bytes32 id);

    event OrderedDepositInserted(
        address indexed token,
        bytes32 indexed id,
        address indexed account,
        int96 stem,
        bytes32 previous,
        bytes32 next
    );
    event OrderedDepositRemoved(address indexed token, bytes32 indexed id);

    function idFor(address account, address token, int96 stem) internal pure returns (bytes32) {
        return keccak256(abi.encode(account, token, stem));
    }

    /// @dev Called AFTER the authoritative crate amount is increased. The hook also
    /// indexes an old, unindexed crate when it first receives more funds after upgrade.
    function onAdd(address account, address token, int96 stem, uint256 addedAmount) external {
        OrderedDepositList storage list = LibAppStorage.diamondStorage().sys.orderedDeposits[token];
        _requireBitmap(list, token);
        bytes32 id = idFor(account, token, stem);
        if (list.nodes[id].account != address(0)) {
            list.indexedAmount += addedAmount;
            return;
        }
        _insert(list, token, account, stem);
    }

    /// @dev Called BEFORE subtraction/deletion. An unindexed legacy crate can always
    /// be withdrawn, without a hint or a backfill transaction.
    function onRemove(
        address account,
        address token,
        int96 stem,
        uint256 amount,
        uint256 oldAmount
    ) external {
        OrderedDepositList storage list = LibAppStorage.diamondStorage().sys.orderedDeposits[token];
        _requireBitmap(list, token);
        bytes32 id = idFor(account, token, stem);
        OrderedDepositNode storage node = list.nodes[id];
        if (node.account == address(0)) return;
        list.indexedAmount -= amount;
        if (amount != oldAmount) return;
        LibAutoConvertPriority.onDelete(token, id);
        bytes32 previous = node.previous;
        bytes32 next = node.next;
        OrderedDepositBucket storage bucket = list.buckets[stem];
        if (bucket.head == id && bucket.tail == id) {
            delete list.buckets[stem];
            LibStemBitmap.unset(list.bitmap, LibStemBitmap.key(stem));
        } else {
            if (bucket.head == id) bucket.head = next;
            if (bucket.tail == id) bucket.tail = previous;
        }
        if (previous == bytes32(0)) list.head = next;
        else list.nodes[previous].next = next;
        if (next == bytes32(0)) list.tail = previous;
        else list.nodes[next].previous = previous;
        delete list.nodes[id];
        --list.count;
        emit OrderedDepositRemoved(token, id);
    }

    function backfill(address token, IOrderedDeposits.Backfill[] calldata deposits) external {
        LibOrderedDepositMigration.authorizeBackfill(token);
        OrderedDepositList storage list = LibAppStorage.diamondStorage().sys.orderedDeposits[token];
        if (!list.enabled) revert OrderedDepositsDisabled(token);
        _requireBitmap(list, token);
        if (deposits.length > MAX_BATCH) revert OrderedDepositsInvalidLimit();
        for (uint256 i; i < deposits.length; ++i) {
            IOrderedDeposits.Backfill calldata d = deposits[i];
            if (d.account == address(0)) revert OrderedDepositsInvalidDeposit();
            // Idempotent: another backfiller or a normal deposit may have indexed it.
            if (list.nodes[idFor(d.account, token, d.stem)].account != address(0)) continue;
            // A live withdrawal can race a pending snapshot batch. Missing/fully withdrawn
            // crates need no node; skip them without rolling back unrelated valid inserts.
            if (
                LibAppStorage
                    .diamondStorage()
                    .accts[d.account]
                    .deposits[LibBytes.packAddressAndStem(token, d.stem)]
                    .amount == 0
            ) continue;
            _insert(list, token, d.account, d.stem);
        }
    }

    function _insert(
        OrderedDepositList storage list,
        address token,
        address account,
        int96 stem
    ) private {
        AppStorage storage s = LibAppStorage.diamondStorage();
        uint256 amount = s.accts[account].deposits[LibBytes.packAddressAndStem(token, stem)].amount;
        if (account == address(0) || amount == 0) revert OrderedDepositsInvalidDeposit();
        bytes32 id = idFor(account, token, stem);
        if (id == bytes32(0)) revert OrderedDepositsInvalidDeposit();
        OrderedDepositBucket storage bucket = list.buckets[stem];
        bytes32 previous = bucket.tail;
        if (previous == bytes32(0)) {
            (bool found, uint96 key) = LibStemBitmap.neighbor(
                list.bitmap,
                LibStemBitmap.key(stem),
                true
            );
            if (found) previous = list.buckets[LibStemBitmap.stem(key)].tail;
            LibStemBitmap.set(list.bitmap, LibStemBitmap.key(stem));
            bucket.head = id;
        }
        bucket.tail = id;
        bytes32 next = previous == bytes32(0) ? list.head : list.nodes[previous].next;
        list.nodes[id] = OrderedDepositNode(previous, next, account, stem, ++list.lastSequence);
        if (previous == bytes32(0)) list.head = id;
        else list.nodes[previous].next = id;
        if (next == bytes32(0)) list.tail = id;
        else list.nodes[next].previous = id;
        ++list.count;
        list.indexedAmount += amount;
        emit OrderedDepositInserted(token, id, account, stem, previous, next);
    }

    function _requireBitmap(OrderedDepositList storage list, address token) private view {
        // This release initializes from unindexed production crates, not a populated
        // pre-release hint index. Never silently interpret its absent buckets as empty.
        if (!list.bitmapEnabled) revert OrderedDepositsLegacyIndex(token);
    }

    function status(address token) external view returns (IOrderedDeposits.Status memory result) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        OrderedDepositList storage list = s.sys.orderedDeposits[token];
        uint256 total = LibOrderedDepositCoverage.total(token);
        // Same predicate as Coverage.complete, using the total already needed in
        // this response instead of reading the Silo/germination totals twice.
        return
            IOrderedDeposits.Status(
                list.enabled,
                list.enabled && list.bitmapEnabled && list.indexedAmount == total,
                list.head,
                list.tail,
                list.count,
                list.indexedAmount,
                total
            );
    }

    function entry(
        address token,
        bytes32 id
    ) public view returns (IOrderedDeposits.Entry memory result) {
        AppStorage storage s = LibAppStorage.diamondStorage();
        OrderedDepositNode storage node = s.sys.orderedDeposits[token].nodes[id];
        if (node.account == address(0)) revert OrderedDepositsUnknownNode(token, id);
        uint256 depositId = LibBytes.packAddressAndStem(token, node.stem);
        return
            IOrderedDeposits.Entry(
                id,
                node.previous,
                node.next,
                node.account,
                node.stem,
                s.accts[node.account].deposits[depositId].amount,
                s.accts[node.account].deposits[depositId].bdv
            );
    }

    function page(
        address token,
        bytes32 afterId,
        uint256 limit
    ) external view returns (IOrderedDeposits.Entry[] memory entries, bytes32 nextAfter) {
        if (limit == 0 || limit > MAX_PAGE) revert OrderedDepositsInvalidLimit();
        OrderedDepositList storage list = LibAppStorage.diamondStorage().sys.orderedDeposits[token];
        if (!list.enabled) revert OrderedDepositsDisabled(token);
        if (afterId != bytes32(0) && list.nodes[afterId].account == address(0)) {
            revert OrderedDepositsUnknownNode(token, afterId);
        }
        bytes32 cursor = afterId == bytes32(0) ? list.head : list.nodes[afterId].next;
        entries = new IOrderedDeposits.Entry[](limit);
        uint256 count;
        bytes32 last;
        while (cursor != bytes32(0) && count < limit) {
            entries[count++] = entry(token, cursor);
            last = cursor;
            cursor = list.nodes[cursor].next;
        }
        assembly ("memory-safe") {
            mstore(entries, count)
        }
        nextAfter = cursor == bytes32(0) ? bytes32(0) : last;
    }
}
