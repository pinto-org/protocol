// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ExactStemBitmap} from "contracts/beanstalk/storage/System.sol";

/// @notice Exact signed-int96 ordering in a 12-level, 256-way radix bitmap.
/// @dev Work is bounded by key width, never by the distance between occupied stems.
library LibStemBitmap {
    function key(int96 stem) internal pure returns (uint96) {
        return uint96(stem) ^ (uint96(1) << 95);
    }

    function stem(uint96 k) internal pure returns (int96) {
        return int96(k ^ (uint96(1) << 95));
    }

    function set(ExactStemBitmap storage self, uint96 k) internal {
        for (uint256 level; level < 12; ++level) {
            uint96 parent = k >> 8;
            uint256 old = self.words[level][parent];
            self.words[level][parent] = old | (uint256(1) << uint8(k));
            if (old != 0) return;
            k = parent;
        }
    }

    function unset(ExactStemBitmap storage self, uint96 k) internal {
        for (uint256 level; level < 12; ++level) {
            uint96 parent = k >> 8;
            uint256 old = self.words[level][parent];
            uint256 updated = old & ~(uint256(1) << uint8(k));
            if (old == updated) return;
            self.words[level][parent] = updated;
            if (updated != 0) return;
            k = parent;
        }
    }

    /// @return found Separate flag: zero is a valid key (the minimum signed stem).
    /// @return result Strict predecessor when before=true, strict successor otherwise.
    function neighbor(
        ExactStemBitmap storage self,
        uint96 k,
        bool before
    ) internal view returns (bool found, uint96 result) {
        for (uint256 level; level < 12; ++level) {
            uint96 parent = k >> 8;
            uint256 bit = uint8(k);
            uint256 mask = before ? (uint256(1) << bit) - 1 : type(uint256).max << (bit + 1);
            uint256 word = self.words[level][parent] & mask;
            if (word != 0) {
                result = (parent << 8) | _extreme(word, before);
                while (level != 0) {
                    --level;
                    word = self.words[level][result];
                    result = (result << 8) | _extreme(word, before);
                }
                return (true, result);
            }
            k = parent;
        }
    }

    function _extreme(uint256 word, bool highest) private pure returns (uint96) {
        // Called only for nonempty words. Isolate the least significant set bit.
        unchecked {
            if (!highest) word &= ~word + 1;
        }
        return uint96(Math.log2(word));
    }
}
