// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Call, IWell, IERC20} from "contracts/interfaces/basin/IWell.sol";
import {IBeanstalkWellFunction} from "contracts/interfaces/basin/IBeanstalkWellFunction.sol";
import {BeanstalkPrice} from "../../price/BeanstalkPrice.sol";
import {ReservesType} from "../../price/WellPrice.sol";
import {IBeanstalk} from "contracts/interfaces/IBeanstalk.sol";
import {IOperatorWhitelist} from "./OperatorWhitelist.sol";
import {LibSiloHelpers} from "contracts/libraries/Silo/LibSiloHelpers.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IPintoFeeWell} from "contracts/interfaces/basin/IPintoFeeWell.sol";

/**
 * @title TractorHelpers
 * @author FordPinto
 * @notice Helper contract for Silo operations. For use with Tractor.
 */
contract TractorHelpers {
    IBeanstalk immutable beanstalk;
    BeanstalkPrice immutable beanstalkPrice;

    enum TokenSort {
        ASC_SEEDS,
        ASC_PRICE
    }

    constructor(address _beanstalk, address _beanstalkPrice) {
        beanstalk = IBeanstalk(_beanstalk);
        beanstalkPrice = BeanstalkPrice(_beanstalkPrice);
    }

    /**
     * @notice Returns the BeanstalkPrice contract address
     */
    function getBeanstalkPrice() external view returns (address) {
        return address(beanstalkPrice);
    }

    /**
     * @notice Returns all whitelisted assets and their seed values, sorted from highest to lowest seeds
     * @return tokens Array of token addresses
     * @return seeds Array of corresponding seed values
     */
    function getSortedWhitelistedTokensBySeeds()
        external
        view
        returns (address[] memory tokens, uint256[] memory seeds)
    {
        // Get whitelisted tokens
        tokens = getWhitelistStatusAddresses();
        seeds = new uint256[](tokens.length);

        // Get seed values for each token
        for (uint256 i = 0; i < tokens.length; i++) {
            seeds[i] = beanstalk.getSeedsForToken(tokens[i]);
        }

        // Sort tokens and seeds arrays (bubble sort)
        (tokens, seeds) = sortTokens(tokens, seeds);

        return (tokens, seeds);
    }

    /**
     * @notice Returns the token with the highest seed value and its seed amount
     * @return highestSeedToken The token address with the highest seed value
     * @return seedAmount The seed value of the highest seed token
     */
    function getHighestSeedToken()
        external
        view
        returns (address highestSeedToken, uint256 seedAmount)
    {
        address[] memory tokens = getWhitelistStatusAddresses();
        require(tokens.length > 0, "No whitelisted tokens");

        highestSeedToken = tokens[0];
        seedAmount = beanstalk.getSeedsForToken(tokens[0]);

        for (uint256 i = 1; i < tokens.length; i++) {
            uint256 currentSeed = beanstalk.getSeedsForToken(tokens[i]);
            if (currentSeed > seedAmount) {
                seedAmount = currentSeed;
                highestSeedToken = tokens[i];
            }
        }

        return (highestSeedToken, seedAmount);
    }

    /**
     * @notice Returns the token with the lowest seed value and its seed amount
     * @return lowestSeedToken The token address with the lowest seed value
     * @return seedAmount The seed value of the lowest seed token
     */
    function getLowestSeedToken()
        external
        view
        returns (address lowestSeedToken, uint256 seedAmount)
    {
        address[] memory tokens = getWhitelistStatusAddresses();
        require(tokens.length > 0, "No whitelisted tokens");

        lowestSeedToken = tokens[0];
        seedAmount = beanstalk.getSeedsForToken(tokens[0]);

        for (uint256 i = 1; i < tokens.length; i++) {
            uint256 currentSeed = beanstalk.getSeedsForToken(tokens[i]);
            if (currentSeed < seedAmount) {
                seedAmount = currentSeed;
                lowestSeedToken = tokens[i];
            }
        }

        return (lowestSeedToken, seedAmount);
    }

    /**
     * @notice Helper function to get the address and stem from a deposit ID
     * @dev This is a copy of LibBytes.unpackAddressAndStem for gas purposes
     * @param depositId The ID of the deposit to get the address and stem for
     * @return token The address of the token
     * @return stem The stem value of the deposit
     */
    function getAddressAndStem(uint256 depositId) public pure returns (address token, int96 stem) {
        return (address(uint160(depositId >> 96)), int96(int256(depositId)));
    }

    /**
     * @notice Returns the index of a token in the whitelisted tokens array
     * @dev Returns 0 for the bean token, otherwise returns the index in the whitelisted tokens array
     * @param token The token to get the index for
     * @return index The index of the token (0 for bean token, otherwise index in whitelisted tokens array)
     */
    function getTokenIndex(address token) public view returns (uint8 index) {
        // This relies on the assumption that the Bean token is whitelisted first
        if (token == beanstalk.getBeanToken()) {
            return 0;
        }
        address[] memory whitelistedTokens = getWhitelistStatusAddresses();
        for (uint256 i = 0; i < whitelistedTokens.length; i++) {
            if (whitelistedTokens[i] == token) {
                return uint8(i);
            }
        }
        revert("Token not found");
    }

    /**
     * @notice Returns arrays of stems and amounts for all deposits, sorted by stem in descending order
     * @dev This function could be made more gas efficient by using a more efficient sorting algorithm
     * @param account The address of the account that owns the deposits
     * @param token The token to get deposits for
     * @return stems Array of stems in descending order
     * @return amounts Array of corresponding amounts for each stem
     */
    function getSortedDeposits(
        address account,
        address token
    ) public view returns (int96[] memory stems, uint256[] memory amounts) {
        uint256[] memory depositIds = beanstalk.getTokenDepositIdsForAccount(account, token);
        if (depositIds.length == 0) revert("No deposits");

        // Initialize arrays with exact size since we know all deposits are valid
        stems = new int96[](depositIds.length);
        amounts = new uint256[](depositIds.length);

        // Collect all deposits
        for (uint256 i = 0; i < depositIds.length; i++) {
            (, int96 stem) = getAddressAndStem(depositIds[i]);
            (uint256 amount, ) = beanstalk.getDeposit(account, token, stem);
            stems[i] = stem;
            amounts[i] = amount;
        }

        // Sort deposits by stem in descending order using bubble sort
        for (uint256 i = 0; i < depositIds.length - 1; i++) {
            for (uint256 j = 0; j < depositIds.length - i - 1; j++) {
                if (stems[j] < stems[j + 1]) {
                    // Swap stems
                    int96 tempStem = stems[j];
                    stems[j] = stems[j + 1];
                    stems[j + 1] = tempStem;

                    // Swap corresponding amounts
                    uint256 tempAmount = amounts[j];
                    amounts[j] = amounts[j + 1];
                    amounts[j + 1] = tempAmount;
                }
            }
        }
    }

    /**
     * @notice Returns the amount of LP tokens that must be withdrawn to receive a specific amount of Beans
     * @param beanAmount The amount of Beans desired
     * @param well The Well LP token address
     * @return lpAmount The amount of LP tokens needed
     */
    function getLPTokensToWithdrawForBeans(
        uint256 beanAmount,
        address well
    ) public view returns (uint256 lpAmount) {
        // Get current reserves if not provided
        uint256[] memory reserves = IWell(well).getReserves();

        // Get bean index in the well
        uint256 beanIndex = beanstalk.getBeanIndex(IWell(well).tokens());

        // Get the well function
        Call memory wellFunction = IWell(well).wellFunction();

        // Calculate current LP supply
        uint256 lpSupplyNow = IBeanstalkWellFunction(wellFunction.target).calcLpTokenSupply(
            reserves,
            wellFunction.data
        );

        // Calculate reserves after removing beans

        (bool feeWell, bytes memory feeResult) = well.staticcall(
            abi.encodeCall(IPintoFeeWell.swapFeeBps, ())
        );
        uint256 feeBps = feeWell && feeResult.length >= 32 ? abi.decode(feeResult, (uint256)) : 0;
        uint256 grossBeanAmount = feeBps == 0
            ? beanAmount
            : Math.mulDiv(beanAmount, 10_000, 10_000 - feeBps, Math.Rounding.Ceil);
        reserves[beanIndex] = reserves[beanIndex] - grossBeanAmount;

        // Calculate new LP supply after removing beans
        uint256 lpSupplyAfter = IBeanstalkWellFunction(wellFunction.target).calcLpTokenSupply(
            reserves,
            wellFunction.data
        );

        // Normalize the reserve-derived invariant contraction into actual ERC-20 LP shares.
        // Fees cause these two supplies to diverge. The one-token exit also charges
        // its current swap fee, already grossed up above (25 bps in this release).
        return
            Math.mulDiv(
                IERC20(well).totalSupply(),
                lpSupplyNow - lpSupplyAfter,
                lpSupplyNow,
                Math.Rounding.Ceil
            );
    }

    /**
     * @notice Returns all whitelisted tokens sorted by seed value (ascending)
     * @return tokenIndices Array of token indices in the whitelisted tokens array, sorted by seed value (ascending)
     * @return seeds Array of corresponding seed values
     */
    function getTokensAscendingSeeds()
        public
        view
        returns (uint8[] memory tokenIndices, uint256[] memory seeds)
    {
        return getTokensAscendingSeeds(false);
    }

    /**
     * @notice Returns all whitelisted tokens sorted by seed value (ascending)
     * @param excludeBean If true, excludes the Bean token from the returned arrays
     * @return tokenIndices Array of token indices in the whitelisted tokens array, sorted by seed value (ascending)
     * @return seeds Array of corresponding seed values
     */
    function getTokensAscendingSeeds(
        bool excludeBean
    ) public view returns (uint8[] memory tokenIndices, uint256[] memory seeds) {
        return getTokens(TokenSort.ASC_SEEDS, excludeBean, 0);
    }

    /**
     * @notice Returns all whitelisted tokens sorted by seed value (ascending), dependent on seedDifference
     * @param seedDifference if nonzero, checks whether the difference between the input token and pinto seeds exceed the difference.
     * @return tokenIndices Array of token indices in the whitelisted tokens array, sorted by seed value (ascending)
     * @return seeds Array of corresponding seed values
     */
    function getTokensAscendingSeedsWithDifference(
        bool excludeBean,
        int256 seedDifference
    ) public view returns (uint8[] memory tokenIndices, uint256[] memory seeds) {
        return getTokens(TokenSort.ASC_SEEDS, excludeBean, seedDifference);
    }

    /**
     * @notice Returns all whitelisted tokens sorted by price (ascending)
     * @return tokenIndices Array of token indices in the whitelisted tokens array, sorted by price (ascending)
     * @return prices Array of corresponding prices
     */
    function getTokensAscendingPrice()
        public
        view
        returns (uint8[] memory tokenIndices, uint256[] memory prices)
    {
        return getTokensAscendingPrice(false);
    }

    /**
     * @notice Returns all whitelisted tokens sorted by price (ascending)
     * @param excludeBean If true, excludes the Bean token from the returned arrays
     * @return tokenIndices Array of token indices in the whitelisted tokens array, sorted by price (ascending)
     * @return prices Array of corresponding prices
     */
    function getTokensAscendingPrice(
        bool excludeBean
    ) public view returns (uint8[] memory tokenIndices, uint256[] memory prices) {
        return getTokens(TokenSort.ASC_PRICE, excludeBean, 0);
    }

    /**
     * @dev internal function that gets the tokens
     * given the sort type, whether we want to exclude beans, and the seed diff (if sort type is asc seeds)
     */
    function getTokens(
        TokenSort sort,
        bool excludeBean,
        int256 seedDifference
    ) internal view returns (uint8[] memory tokenIndices, uint256[] memory values) {
        // Get whitelisted tokens with their status
        IBeanstalk.WhitelistStatus[] memory ws = beanstalk.getWhitelistStatuses();
        require(ws.length > 0, "No whitelisted tokens");

        // Initialize arrays with the count of active whitelistStatus
        tokenIndices = new uint8[](ws.length);
        values = new uint256[](ws.length);

        (tokenIndices, values) = getIndicesAndValues(
            ws,
            excludeBean,
            seedDifference,
            sort,
            tokenIndices,
            values
        );

        // Sort values if length greater than 1.
        if (tokenIndices.length > 1) {
            (tokenIndices, values) = sortTokenIndices(tokenIndices, values);
        }
    }

    /**
     * @dev contains internal logic to getIndicesAndValues
     */
    function getIndicesAndValues(
        IBeanstalk.WhitelistStatus[] memory ws,
        bool excludeBean,
        int256 seedDifference, // only used if sort.ASC_SEEDS is enabled.
        TokenSort sort,
        uint8[] memory tokenIndices,
        uint256[] memory values
    ) internal view returns (uint8[] memory, uint256[] memory) {
        // initialize variables, set based on `sort` type.
        BeanstalkPrice.Prices memory p;
        uint256 beanSeeds;

        address beanToken = beanstalk.getBeanToken();

        if (sort == TokenSort.ASC_PRICE) {
            p = _fetchPricesForAscendingSort(excludeBean);
        } else if (sort == TokenSort.ASC_SEEDS && seedDifference != 0) {
            beanSeeds = beanstalk.getSeedsForToken(beanToken);
        }
        // `tokenIndices` uses the original index from whitelistStatuses in order to
        // determine what token to use. Thus, `activeIndex` is used to set the entry in the array,
        // and `i` is used to denote the index of `whitelistStatuses`.
        uint256 activeIndex = 0;
        for (uint256 i; i < ws.length; i++) {
            if (!ws[i].isWhitelisted) continue;
            // Skip Bean token if excludeBean is true
            if (excludeBean && ws[i].token == beanToken) continue;

            if (sort == TokenSort.ASC_PRICE) {
                if (p.liquidity == 0) {
                    if (ws[i].token != beanToken) continue;
                    tokenIndices[activeIndex] = uint8(i);
                    values[activeIndex] = 0;
                } else {
                    uint256 tokenPrice = getTokenPrice(ws[i].token, p);
                    // Skip uninitialized/unpriced Wells (price == 0) so they never sort
                    // ahead of Pinto or priced Wells in LOWEST_PRICE_STRATEGY.
                    if (tokenPrice == 0 && ws[i].token != beanToken) continue;
                    tokenIndices[activeIndex] = uint8(i);
                    values[activeIndex] = tokenPrice;
                }
            } else if (sort == TokenSort.ASC_SEEDS) {
                uint256 tokenSeeds = beanstalk.getSeedsForToken(ws[i].token);
                if (
                    seedDifference != 0 &&
                    !checkForSeedDifference(tokenSeeds, beanSeeds, seedDifference)
                ) {
                    continue;
                }
                tokenIndices[activeIndex] = uint8(i);
                values[activeIndex] = tokenSeeds;
            }

            activeIndex++;
        }

        if (sort == TokenSort.ASC_PRICE && activeIndex == 0) {
            revert BeanstalkPrice.NoUsableLiquidity();
        }

        assembly {
            mstore(tokenIndices, activeIndex)
            mstore(values, activeIndex)
        }

        return (tokenIndices, values);
    }

    function _fetchPricesForAscendingSort(
        bool excludeBean
    ) internal view returns (BeanstalkPrice.Prices memory p) {
        try beanstalkPrice.price(ReservesType.INSTANTANEOUS_RESERVES) returns (
            BeanstalkPrice.Prices memory prices
        ) {
            return prices;
        } catch (bytes memory reason) {
            bytes4 selector = reason.length == 4 ? bytes4(reason) : bytes4(0);
            if (
                selector == BeanstalkPrice.NoUsableLiquidity.selector ||
                selector == bytes4(keccak256("NotInitialized()"))
            ) {
                if (excludeBean) {
                    revert BeanstalkPrice.NoUsableLiquidity();
                }
                // Return zero-initialized Prices (p.liquidity == 0) as the no-usable-liquidity sentinel.
                return p;
            }
            assembly {
                revert(add(reason, 32), mload(reason))
            }
        }
    }

    /**
     * @notice Helper function to get the price of a token from BeanstalkPrice
     * @param token The token to get the price for
     * @param p The Prices struct from BeanstalkPrice
     * @return price The price of the token
     */
    function getTokenPrice(
        address token,
        BeanstalkPrice.Prices memory p
    ) internal view returns (uint256 price) {
        address bean = beanstalk.getBeanToken();
        if (token == bean) {
            return p.price;
        }
        // Find the non-Bean token in the pool's tokens array
        for (uint256 j = 0; j < p.ps.length; j++) {
            if (p.ps[j].pool == token) {
                return p.ps[j].price;
            }
        }
        revert("Token price not found");
    }

    /**
     * @notice Sorts tokens in ascending order based on the index array
     * @param tokens The tokens to sort
     * @param index The index array
     * @return sortedTokens The sorted tokens
     * @return sortedIndex The sorted index
     */
    function sortTokens(
        address[] memory tokens,
        uint256[] memory index
    ) internal pure returns (address[] memory, uint256[] memory) {
        for (uint256 i = 0; i < tokens.length - 1; i++) {
            for (uint256 j = 0; j < tokens.length - i - 1; j++) {
                uint256 j1 = j + 1;
                if (index[j] < index[j1]) {
                    // Swap index
                    (index[j], index[j1]) = (index[j1], index[j]);

                    // Swap corresponding tokens
                    (tokens[j], tokens[j1]) = (tokens[j1], tokens[j]);
                }
            }
        }
        return (tokens, index);
    }

    function sortTokenIndices(
        uint8[] memory tokenIndices,
        uint256[] memory index
    ) internal pure returns (uint8[] memory, uint256[] memory) {
        for (uint256 i = 0; i < tokenIndices.length - 1; i++) {
            for (uint256 j = 0; j < tokenIndices.length - i - 1; j++) {
                uint256 j1 = j + 1;
                if (index[j] > index[j1]) {
                    // Swap index
                    (index[j], index[j1]) = (index[j1], index[j]);

                    // Swap token indices
                    (tokenIndices[j], tokenIndices[j1]) = (tokenIndices[j1], tokenIndices[j]);
                }
            }
        }
        return (tokenIndices, index);
    }

    /**
     * @notice Checks if the current operator is whitelisted
     * @param whitelistedOperators Array of whitelisted operator addresses
     * @return isWhitelisted Whether the current operator is whitelisted
     */
    function isOperatorWhitelisted(
        address[] calldata whitelistedOperators
    ) external view returns (bool) {
        // If there are no whitelisted operators, pass in, accept any operator
        if (whitelistedOperators.length == 0) {
            return true;
        }

        address currentOperator = beanstalk.operator();
        for (uint256 i = 0; i < whitelistedOperators.length; i++) {
            address checkAddress = whitelistedOperators[i];
            if (checkAddress == currentOperator) {
                return true;
            } else {
                // Skip if address is a precompiled contract (address < 0x20)
                if (uint160(checkAddress) <= 0x20) continue;

                // Check if the address is a contract before attempting staticcall
                uint256 size;
                assembly {
                    size := extcodesize(checkAddress)
                }

                if (size > 0) {
                    try
                        IOperatorWhitelist(checkAddress).checkOperatorWhitelist(currentOperator)
                    returns (bool success) {
                        if (success) {
                            return true;
                        }
                    } catch {
                        // If the call fails, continue to the next address
                        continue;
                    }
                }
            }
        }
        return false;
    }

    /**
     * @notice Combines multiple withdrawal plans into a single plan
     * @dev This function aggregates the amounts used from each deposit across all plans
     * @param plans Array of withdrawal plans to combine
     * @return combinedPlan A single withdrawal plan that represents the total usage across all input plans
     */
    function combineWithdrawalPlans(
        LibSiloHelpers.WithdrawalPlan[] memory plans
    ) external view returns (LibSiloHelpers.WithdrawalPlan memory) {
        // Call the library function directly
        return LibSiloHelpers.combineWithdrawalPlans(plans, beanstalk);
    }

    /**
     * @notice Returns the addresses of all whitelisted tokens, even those that have been Dewhitelisted
     * @return addresses The addresses of all whitelisted tokens
     */
    function getWhitelistStatusAddresses() public view returns (address[] memory) {
        IBeanstalk.WhitelistStatus[] memory whitelistStatuses = beanstalk.getWhitelistStatuses();
        address[] memory addresses = new address[](whitelistStatuses.length);
        for (uint256 i = 0; i < whitelistStatuses.length; i++) {
            addresses[i] = whitelistStatuses[i].token;
        }
        return addresses;
    }

    /**
     * @notice Verifies if the difference between the token seeds and the bean seeds exceeds the seed difference
     * @param tokenSeeds The seeds of the token
     * @param beanSeeds The seeds of the bean
     * @param seedDifference The seed difference
     * @return true if the difference exceeds the seed difference, false otherwise
     * @dev `checkForSeedDifference` should only be called when `seedDifference` is nonZero
     */
    function checkForSeedDifference(
        uint256 tokenSeeds,
        uint256 beanSeeds,
        int256 seedDifference
    ) public pure returns (bool) {
        if (seedDifference > 0) {
            // bean seeds needs to be at least token seeds + seed difference
            // to be valid
            return beanSeeds >= tokenSeeds && beanSeeds - tokenSeeds >= uint256(seedDifference);
        } else if (seedDifference == 0) {
            return beanSeeds >= tokenSeeds;
        } else {
            // if the difference is negative, the bean seeds
            // can be UP TO |seedDifference| less than the token seeds.
            if (beanSeeds >= tokenSeeds) {
                return true;
            }
            uint256 allowedShortfall = uint256(-(seedDifference + 1)) + 1;
            return tokenSeeds - beanSeeds <= allowedShortfall;
        }
    }

    struct PostSyncWellState {
        bool unsynced;
        IERC20[] tokens;
        uint256[] balances;
        uint256 beanIndex;
        address wfTarget;
        bytes wfData;
        uint256 kAfter;
        uint256 syncedSupply;
        uint256 feeBps;
    }

    /// @notice Returns true if `well`'s token balances differ from its stored reserves.
    function isWellUnsynced(address well) external view returns (bool) {
        IERC20[] memory tokens;
        try IWell(well).tokens() returns (IERC20[] memory t) {
            tokens = t;
        } catch {
            return false;
        }
        uint256[] memory reserves;
        try IWell(well).getReserves() returns (uint256[] memory r) {
            reserves = r;
        } catch {
            return false;
        }
        for (uint256 i = 0; i < tokens.length && i < reserves.length; i++) {
            try tokens[i].balanceOf(well) returns (uint256 bal) {
                if (bal != reserves[i]) return true;
            } catch {
                return false;
            }
        }
        return false;
    }

    /// @notice Returns `well`'s max LP convertible to peg using post-sync live balances if unsynced.
    function getPostSyncMaxLpToPeg(address well) external view returns (uint256 maxLp, bool ok) {
        address beanToken = beanstalk.getBeanToken();
        PostSyncWellState memory st = _loadPostSyncWellState(well, beanToken);
        if (!st.unsynced) {
            try beanstalk.getMaxAmountIn(well, beanToken) returns (uint256 wellMaxLp) {
                return (wellMaxLp, true);
            } catch {
                return (0, false);
            }
        }
        uint256 len = st.tokens.length;
        uint256[] memory ratios = new uint256[](len);
        bool isMillion;
        for (uint256 i = 0; i < len; i++) {
            if (i != st.beanIndex && IERC20Metadata(address(st.tokens[i])).decimals() <= 8) {
                isMillion = true;
            }
        }
        for (uint256 i = 0; i < len; i++) {
            if (i == st.beanIndex) {
                ratios[i] = isMillion ? 1e12 : 1e6;
            } else {
                ratios[i] = isMillion
                    ? beanstalk.getMillionUsdPrice(address(st.tokens[i]), 0)
                    : beanstalk.getUsdTokenPrice(address(st.tokens[i]));
                if (ratios[i] == 0) return (0, false);
            }
        }
        uint256 origBean = st.balances[st.beanIndex];
        uint256 beansAtPeg = IBeanstalkWellFunction(st.wfTarget).calcReserveAtRatioLiquidity(
            st.balances,
            st.beanIndex,
            ratios,
            st.wfData
        );
        if (origBean <= beansAtPeg || st.kAfter == 0) return (0, true);
        st.balances[st.beanIndex] = beansAtPeg;
        uint256 kAtPeg = IBeanstalkWellFunction(st.wfTarget).calcLpTokenSupply(
            st.balances,
            st.wfData
        );
        st.balances[st.beanIndex] = origBean;
        return (
            kAtPeg < st.kAfter ? Math.mulDiv(st.syncedSupply, st.kAfter - kAtPeg, st.kAfter) : 0,
            true
        );
    }

    /// @notice Quotes net Bean output for burning `lpAmount` of `well` using post-sync live balances if unsynced.
    function getPostSyncRemoveLiquidityBeanOut(
        address well,
        uint256 lpAmount
    ) external view returns (uint256 beansOut, bool ok) {
        address beanToken = beanstalk.getBeanToken();
        PostSyncWellState memory st = _loadPostSyncWellState(well, beanToken);
        if (!st.unsynced) {
            try IWell(well).getRemoveLiquidityOneTokenOut(lpAmount, IERC20(beanToken)) returns (
                uint256 quoted
            ) {
                return (quoted, true);
            } catch {
                return (0, false);
            }
        }
        if (lpAmount == 0 || lpAmount >= st.syncedSupply || st.syncedSupply == 0) {
            return (0, false);
        }
        uint256 remainingK = Math.mulDiv(
            st.kAfter,
            st.syncedSupply - lpAmount,
            st.syncedSupply,
            Math.Rounding.Ceil
        );
        uint256 newBeanReserve = IBeanstalkWellFunction(st.wfTarget).calcReserve(
            st.balances,
            st.beanIndex,
            remainingK,
            st.wfData
        );
        uint256 origBean = st.balances[st.beanIndex];
        uint256 grossOut = origBean > newBeanReserve ? origBean - newBeanReserve : 0;
        uint256 netOut = st.feeBps > 0 && st.feeBps < 10_000
            ? Math.mulDiv(grossOut, 10_000 - st.feeBps, 10_000)
            : grossOut;
        return (netOut, true);
    }

    /// @notice Quotes LP needed to withdraw `beansNeeded` from `well` using post-sync live balances if unsynced.
    function getPostSyncLpForBeans(
        address well,
        uint256 beansNeeded
    ) external view returns (uint256 lpNeeded, bool ok) {
        address beanToken = beanstalk.getBeanToken();
        PostSyncWellState memory st = _loadPostSyncWellState(well, beanToken);
        if (!st.unsynced) {
            try this.getLPTokensToWithdrawForBeans(beansNeeded, well) returns (uint256 lp) {
                return (lp, true);
            } catch {
                return (0, false);
            }
        }
        if (st.kAfter == 0 || st.syncedSupply == 0) return (0, false);
        uint256 grossNeeded = st.feeBps > 0 && st.feeBps < 10_000
            ? Math.mulDiv(beansNeeded, 10_000, 10_000 - st.feeBps, Math.Rounding.Ceil)
            : beansNeeded;
        uint256 origBean = st.balances[st.beanIndex];
        if (grossNeeded >= origBean) return (0, false);
        st.balances[st.beanIndex] = origBean - grossNeeded;
        uint256 kTarget = IBeanstalkWellFunction(st.wfTarget).calcLpTokenSupply(
            st.balances,
            st.wfData
        );
        st.balances[st.beanIndex] = origBean;
        return (
            kTarget < st.kAfter
                ? Math.mulDiv(st.syncedSupply, st.kAfter - kTarget, st.kAfter, Math.Rounding.Ceil)
                : 0,
            true
        );
    }

    function _loadPostSyncWellState(
        address well,
        address beanToken
    ) private view returns (PostSyncWellState memory st) {
        IERC20[] memory tokens;
        try IWell(well).tokens() returns (IERC20[] memory t) {
            tokens = t;
        } catch {
            return st;
        }
        uint256[] memory stored;
        try IWell(well).getReserves() returns (uint256[] memory r) {
            stored = r;
        } catch {
            return st;
        }
        if (tokens.length < 2 || tokens.length != stored.length) return st;

        uint256[] memory balances = new uint256[](tokens.length);
        uint256 beanIndex = type(uint256).max;
        bool unsynced;
        for (uint256 i = 0; i < tokens.length; i++) {
            if (address(tokens[i]) == beanToken) beanIndex = i;
            try tokens[i].balanceOf(well) returns (uint256 bal) {
                balances[i] = bal;
                if (bal != stored[i]) unsynced = true;
            } catch {
                return st;
            }
        }
        if (!unsynced || beanIndex == type(uint256).max) return st;

        Call memory wf = IWell(well).wellFunction();
        uint256 kBefore = IBeanstalkWellFunction(wf.target).calcLpTokenSupply(stored, wf.data);
        uint256 kAfter = IBeanstalkWellFunction(wf.target).calcLpTokenSupply(balances, wf.data);
        uint256 supply = IERC20(well).totalSupply();
        st.unsynced = true;
        st.tokens = tokens;
        st.balances = balances;
        st.beanIndex = beanIndex;
        st.wfTarget = wf.target;
        st.wfData = wf.data;
        st.kAfter = kAfter;
        st.syncedSupply = (kBefore > 0 && kAfter > kBefore)
            ? supply + Math.mulDiv(supply, kAfter - kBefore, kBefore)
            : supply;
        st.feeBps = _trySwapFeeBps(well);
    }

    function _trySwapFeeBps(address well) private view returns (uint256 feeBps) {
        bytes4 sel = bytes4(keccak256("swapFeeBps()"));
        assembly {
            mstore(0x00, sel)
            let ok := staticcall(20000, well, 0x00, 0x04, 0x00, 0x20)
            if and(ok, eq(returndatasize(), 0x20)) {
                let raw := mload(0x00)
                if lt(raw, 10000) {
                    feeBps := raw
                }
            }
        }
    }

    struct PostTipWellState {
        bool valid;
        bool isFeeWell;
        Call wellFunction;
        uint256[] reserves;
        uint256 beanIndex;
        uint256 supply;
        uint256 curveSupply;
        uint256 feeBps;
    }

    uint256 private constant FEE_DENOMINATOR = 10_000;

    /**
     * @notice Simulates the exact post-tip Well state after `removeLiquidityOneToken(tipLp, bean)`.
     * @dev Matches both `PintoFeeWell` (with buy-and-burn fee settled back to the target invariant)
     * and legacy fee-free Basin Wells (`feeBps == 0`), so preview quotes never overstate actual
     * execution output from separate-withdrawal fee or curve rounding.
     */
    function buildPostTipWellState(
        address well,
        address beanToken,
        uint256 tipLp
    ) public view returns (PostTipWellState memory state) {
        IERC20[] memory tokens;
        uint256[] memory reserves;
        Call memory wf;
        uint256 supply;
        try IWell(well).tokens() returns (IERC20[] memory t) {
            tokens = t;
        } catch {
            return state;
        }
        bool foundBean;
        uint256 beanIndex;
        for (uint256 i = 0; i < tokens.length; i++) {
            if (address(tokens[i]) == beanToken) {
                beanIndex = i;
                foundBean = true;
                break;
            }
        }
        if (!foundBean) return state;

        try IWell(well).getReserves() returns (uint256[] memory r) {
            reserves = r;
        } catch {
            return state;
        }
        if (reserves.length <= beanIndex) return state;

        try IERC20(well).totalSupply() returns (uint256 s) {
            supply = s;
        } catch {
            return state;
        }
        if (supply == 0 || tipLp >= supply) return state;

        try IWell(well).wellFunction() returns (Call memory w) {
            wf = w;
        } catch {
            return state;
        }

        bool isFeeWell;
        uint256 feeBps;
        try IPintoFeeWell(well).swapFeeBps() returns (uint256 fee) {
            if (fee >= FEE_DENOMINATOR) return state;
            isFeeWell = true;
            feeBps = fee;
        } catch {
            isFeeWell = false;
            feeBps = 0;
        }

        uint256 targetCurve;
        if (isFeeWell) {
            uint256 curveSupply0;
            try IBeanstalkWellFunction(wf.target).calcLpTokenSupply(reserves, wf.data) returns (
                uint256 c0
            ) {
                curveSupply0 = c0;
            } catch {
                return state;
            }
            targetCurve = Math.mulDiv(curveSupply0, supply - tipLp, supply, Math.Rounding.Ceil);
        } else {
            // Legacy Basin Wells (`Well.sol`) quote directly from `totalSupply() - tipLp`.
            targetCurve = supply - tipLp;
        }

        uint256 newBeanReserve;
        try
            IBeanstalkWellFunction(wf.target).calcReserve(reserves, beanIndex, targetCurve, wf.data)
        returns (uint256 nr) {
            newBeanReserve = nr;
        } catch {
            return state;
        }
        if (newBeanReserve >= reserves[beanIndex]) return state;

        // After the tip withdrawal (and `_burnFeeToCurve` on fee Wells), the bean reserve equals
        // `newBeanReserve` and total LP supply is `supply - tipLp`.
        reserves[beanIndex] = newBeanReserve;
        uint256 postTipSupply = supply - tipLp;
        uint256 postTipCurveSupply = postTipSupply;
        if (isFeeWell) {
            try IBeanstalkWellFunction(wf.target).calcLpTokenSupply(reserves, wf.data) returns (
                uint256 c1
            ) {
                postTipCurveSupply = c1;
            } catch {
                return state;
            }
        }

        state.valid = true;
        state.isFeeWell = isFeeWell;
        state.wellFunction = wf;
        state.reserves = reserves;
        state.beanIndex = beanIndex;
        state.supply = postTipSupply;
        state.curveSupply = postTipCurveSupply;
        state.feeBps = feeBps;
    }

    function quoteFromPostTipState(
        PostTipWellState memory state,
        uint256 lpAmountIn
    ) public view returns (uint256) {
        if (!state.valid || lpAmountIn == 0 || lpAmountIn > state.supply || state.supply == 0) {
            return 0;
        }
        uint256 targetCurve = state.isFeeWell
            ? Math.mulDiv(
                state.curveSupply,
                state.supply - lpAmountIn,
                state.supply,
                Math.Rounding.Ceil
            )
            : state.supply - lpAmountIn;
        uint256 newBeanReserve;
        try
            IBeanstalkWellFunction(state.wellFunction.target).calcReserve(
                state.reserves,
                state.beanIndex,
                targetCurve,
                state.wellFunction.data
            )
        returns (uint256 nr) {
            newBeanReserve = nr;
        } catch {
            return 0;
        }
        if (newBeanReserve >= state.reserves[state.beanIndex]) return 0;
        uint256 grossOut = state.reserves[state.beanIndex] - newBeanReserve;
        return Math.mulDiv(grossOut, FEE_DENOMINATOR - state.feeBps, FEE_DENOMINATOR);
    }

    function _calcPostTipLpTarget(
        PostTipWellState memory state,
        uint256 remainingBeansNeeded,
        uint256 postTipMaxLpToPeg
    ) private view returns (uint256 lpTarget) {
        uint256 grossNeeded = state.feeBps == 0
            ? remainingBeansNeeded
            : Math.mulDiv(
                remainingBeansNeeded,
                FEE_DENOMINATOR,
                FEE_DENOMINATOR - state.feeBps,
                Math.Rounding.Ceil
            );
        if (grossNeeded >= state.reserves[state.beanIndex]) return postTipMaxLpToPeg;

        uint256[] memory reservesAfter = new uint256[](state.reserves.length);
        for (uint256 i = 0; i < state.reserves.length; i++) {
            reservesAfter[i] = state.reserves[i];
        }
        reservesAfter[state.beanIndex] -= grossNeeded;

        uint256 curveAfter;
        try
            IBeanstalkWellFunction(state.wellFunction.target).calcLpTokenSupply(
                reservesAfter,
                state.wellFunction.data
            )
        returns (uint256 ca) {
            curveAfter = ca;
        } catch {
            return postTipMaxLpToPeg;
        }
        if (state.isFeeWell) {
            if (curveAfter >= state.curveSupply) return 0;
            lpTarget = Math.mulDiv(
                state.supply,
                state.curveSupply - curveAfter,
                state.curveSupply,
                Math.Rounding.Ceil
            );
        } else {
            // Legacy Basin Wells quote against ERC-20 LP supply directly; if reserve rounding
            // leaves `curveAfter >= state.supply`, even 1 wei of LP covers `remainingBeansNeeded`.
            lpTarget = curveAfter >= state.supply ? 1 : state.supply - curveAfter;
        }
        if (lpTarget > postTipMaxLpToPeg) {
            lpTarget = postTipMaxLpToPeg;
        } else if (
            lpTarget < postTipMaxLpToPeg &&
            quoteFromPostTipState(state, lpTarget) < remainingBeansNeeded
        ) {
            lpTarget += 1;
        }
    }

    function calcConvertUpWellLpTarget(
        address sourceToken,
        address beanToken,
        uint256 remainingBeansNeeded,
        uint256 tipLp
    )
        external
        view
        returns (
            uint256 lpTarget,
            uint256 postTipMaxLpToPeg,
            uint256 postTipMaxBeansToPeg,
            PostTipWellState memory postTip
        )
    {
        uint256 maxLpToPeg;
        try beanstalk.getMaxAmountIn(sourceToken, beanToken) returns (uint256 maxLp) {
            maxLpToPeg = maxLp;
        } catch {
            return (0, 0, 0, postTip);
        }
        if (maxLpToPeg <= tipLp) return (0, 0, 0, postTip);
        postTipMaxLpToPeg = maxLpToPeg - tipLp;

        if (tipLp == 0) {
            try
                IWell(sourceToken).getRemoveLiquidityOneTokenOut(
                    postTipMaxLpToPeg,
                    IERC20(beanToken)
                )
            returns (uint256 maxBeans) {
                postTipMaxBeansToPeg = maxBeans;
            } catch {
                return (0, 0, 0, postTip);
            }
            if (postTipMaxBeansToPeg == 0) return (0, 0, 0, postTip);

            if (postTipMaxBeansToPeg <= remainingBeansNeeded) {
                lpTarget = postTipMaxLpToPeg;
            } else {
                try this.getLPTokensToWithdrawForBeans(remainingBeansNeeded, sourceToken) returns (
                    uint256 lpNeeded
                ) {
                    lpTarget = lpNeeded > postTipMaxLpToPeg ? postTipMaxLpToPeg : lpNeeded;
                } catch {
                    lpTarget = postTipMaxLpToPeg;
                }
            }
        } else {
            postTip = buildPostTipWellState(sourceToken, beanToken, tipLp);
            if (!postTip.valid) return (0, 0, 0, postTip);

            postTipMaxBeansToPeg = quoteFromPostTipState(postTip, postTipMaxLpToPeg);
            if (postTipMaxBeansToPeg == 0) return (0, 0, 0, postTip);

            if (postTipMaxBeansToPeg <= remainingBeansNeeded) {
                lpTarget = postTipMaxLpToPeg;
            } else {
                lpTarget = _calcPostTipLpTarget(postTip, remainingBeansNeeded, postTipMaxLpToPeg);
            }
        }
    }
}
