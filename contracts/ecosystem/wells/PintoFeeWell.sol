// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {ReentrancyGuardUpgradeable} from "@beanstalk/wells1.2/lib/openzeppelin-contracts-upgradeable/contracts/security/ReentrancyGuardUpgradeable.sol";
import {ERC20PermitUpgradeable} from "@beanstalk/wells1.2/lib/openzeppelin-contracts-upgradeable/contracts/token/ERC20/extensions/ERC20PermitUpgradeable.sol";
import {IERC20, SafeERC20} from "@beanstalk/wells1.2/lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPintoWellBase, Call} from "contracts/ecosystem/wells/base/IWell.sol";
import {IWellErrors} from "contracts/ecosystem/wells/base/IWellErrors.sol";
import {IPump} from "contracts/interfaces/basin/pumps/IPump.sol";
import {IWellFunction} from "contracts/interfaces/basin/IWellFunction.sol";
import {LibWellBytes} from "contracts/ecosystem/wells/base/LibWellBytes.sol";
import {ClonePlus} from "contracts/ecosystem/wells/base/ClonePlus.sol";
import {PintoWellFeeMath} from "contracts/ecosystem/wells/PintoWellFeeMath.sol";
import {PintoWellFlow} from "contracts/ecosystem/wells/PintoWellFlow.sol";
import {IPintoFeeSettings, PINTO_MAX_FEE_BPS} from "contracts/interfaces/basin/IPintoFeeSettings.sol";

interface IPintoBurnable {
    function burn(uint256 amount) external;
}

/**
 * @title Pinto Fee Well
 * @author Pinto contributors; derived from Basin Well 1.2
 * @dev A Well is a constant function AMM allowing the provisioning of liquidity
 * into a single pooled on-chain liquidity position.
 *
 * Rebasing Tokens:
 * - Positive rebasing tokens are supported by Wells, but any tokens recieved from a
 *   rebase will not be rewarded to LP holders and instead can be extracted by anyone
 *   using `skim`, `sync` or `shift`.
 * - Negative rebasing tokens should not be used in Well as the effect of a negative
 *   rebase will be realized by users interacting with the Well, not LP token holders.
 *
 * Fee on Tranfer (FoT) Tokens:
 * - When transferring fee on transfer tokens to a Well (swapping from or adding liquidity),
 *   use `swapFromFeeOnTrasfer` or `addLiquidityFeeOnTransfer`. `swapTo` does not support
 *   fee on transfer tokens (See {swapTo}).
 * - When recieving fee on transfer tokens from a Well (swapping to and removing liquidity),
 *   INCLUDE the fee that is taken on transfer when calculating amount out values.
 */
contract PintoFeeWell is
    ERC20PermitUpgradeable,
    IPintoWellBase,
    IWellErrors,
    ReentrancyGuardUpgradeable,
    ClonePlus
{
    using SafeERC20 for IERC20;

    uint256 private constant PACKED_ADDRESS = 20;
    uint256 private constant ONE_WORD_PLUS_PACKED_ADDRESS = 52; // For gas efficiency purposes
    bytes32 private constant RESERVES_STORAGE_SLOT =
        0x4bba01c388049b5ebd30398b65e8ad45b632802c5faf4964e58085ea8ab03715; // bytes32(uint256(keccak256("reserves.storage.slot")) - 1);
    bytes32 private constant PINTO_PROTOCOL_STORAGE_SLOT =
        bytes32(uint256(keccak256("pinto.fee.well.protocol.storage")) - 1);
    bytes32 internal constant PINTO_WELL_IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    error InvalidPintoProtocol();
    error NotPintoProtocol();
    error InvalidFeeSettings();
    error ZeroInputForOutput();

    // Embedded in the implementation bytecode, including when called through clones/proxies.
    // No Well storage slot or permissionless settings-replacement hook is introduced.
    IPintoFeeSettings public immutable feeSettings;

    event PintoProtocolInitialized(
        address indexed protocol,
        IERC20 indexed pinto,
        uint256 swapFeeBps
    );
    event PintoFeeBurned(uint256 amount);

    constructor(IPintoFeeSettings settings) {
        if (address(settings).code.length == 0) revert InvalidFeeSettings();
        feeSettings = settings;
        if (
            settings.feeBpsForWell(address(this)) > PINTO_MAX_FEE_BPS ||
            settings.versionForWell(address(this)) == 0
        ) {
            revert InvalidFeeSettings();
        }
        // Disable Initializers to prevent the init function from being callable on the implementation contract
        _disableInitializers();
    }

    function init(string memory _name, string memory _symbol) external virtual initializer {
        _initializeWell(_name, _symbol);
    }

    /**
     * @notice Initializes a directly bored fee Well and its constrained fee-free removal caller.
     * @dev Production UUPS upgrades use `initializePintoProtocol` on the upgradeable implementation.
     */
    function init(
        string memory _name,
        string memory _symbol,
        address _protocol
    ) external virtual initializer {
        _initializeWell(_name, _symbol);
        _initializePintoProtocol(_protocol);
    }

    function _initializeWell(string memory _name, string memory _symbol) internal onlyInitializing {
        __ERC20Permit_init(_name);
        __ERC20_init(_name, _symbol);
        __ReentrancyGuard_init();

        IERC20[] memory _tokens = tokens();
        uint256 tokensLength = _tokens.length;
        // Fee settlement buys/burns token zero. This implementation only supports Pinto pairs.
        if (tokensLength != 2) revert InvalidTokens();
        for (uint256 i; i < tokensLength - 1; ++i) {
            for (uint256 j = i + 1; j < tokensLength; ++j) {
                if (_tokens[i] == _tokens[j]) {
                    revert DuplicateTokens(_tokens[i]);
                }
            }
        }
    }

    function pintoProtocol() public view returns (address protocolAddress) {
        bytes32 slot = PINTO_PROTOCOL_STORAGE_SLOT;
        assembly {
            protocolAddress := sload(slot)
        }
    }

    /// @notice Native quote atoms with 18 extra decimals. A new implementation always
    /// requires a fresh controller baseline; zero does not claim pre-upgrade coverage.
    function tradingFlow()
        external
        view
        readOnlyNonReentrant
        returns (uint256 version, int256 cumulative, uint256 invalidity)
    {
        PintoWellFlow.State storage flow = PintoWellFlow.state();
        return (1, flow.cumulative, flow.invalidity);
    }

    function pintoToken() public pure returns (IERC20) {
        return tokens()[0];
    }

    /**
     * @notice Returns the active ERC-1967 implementation when called through a production Well proxy.
     * @dev A directly bored Well has no value in this slot and returns address(0). Exposing the slot
     * lets Beanstalk bind an auto-convert configuration to the precise implementation clone and base.
     */
    function pintoWellImplementation() public view returns (address implementation_) {
        bytes32 slot = PINTO_WELL_IMPLEMENTATION_SLOT;
        assembly {
            implementation_ := sload(slot)
        }
    }

    /**
     * @notice Shared configurable rate for execution and quote paths, initially 0.25%.
     * @dev Each charged operation reads once. Failed reads revert; never waive the fee.
     * The Well enforces its own bound even if deployed against different settings code.
     */
    function swapFeeBps() public view virtual returns (uint256) {
        uint256 fee = feeSettings.feeBpsForWell(address(this));
        if (fee > PINTO_MAX_FEE_BPS) revert InvalidFeeSettings();
        return fee;
    }

    function _initializePintoProtocol(address protocolAddress) internal {
        if (protocolAddress == address(0) || pintoProtocol() != address(0))
            revert InvalidPintoProtocol();
        if (numberOfTokens() != 2) revert InvalidTokens();
        bytes32 slot = PINTO_PROTOCOL_STORAGE_SLOT;
        assembly {
            sstore(slot, protocolAddress)
        }
        emit PintoProtocolInitialized(protocolAddress, pintoToken(), swapFeeBps());
    }

    modifier onlyPintoProtocol() {
        if (msg.sender == address(0) || msg.sender != pintoProtocol()) revert NotPintoProtocol();
        _;
    }

    function isInitialized() external view returns (bool) {
        return _getInitializedVersion() > 0;
    }

    //////////////////// WELL DEFINITION ////////////////////

    /// This Well uses a dynamic immutable storage layout. Immutable storage is
    /// used for gas-efficient reads during Well operation. The Well must be
    /// created by cloning with a pre-encoded byte string containing immutable
    /// data.
    ///
    /// Let n = number of tokens
    ///     m = length of well function data (bytes)
    ///
    /// TYPE        NAME                       LOCATION (CONSTANT)
    /// ==============================================================
    /// address     aquifer()                  0        (LOC_AQUIFER_ADDR)
    /// uint256     numberOfTokens()           20       (LOC_TOKENS_COUNT)
    /// address     wellFunctionAddress()      52       (LOC_WELL_FUNCTION_ADDR)
    /// uint256     wellFunctionDataLength()   72       (LOC_WELL_FUNCTION_DATA_LENGTH)
    /// uint256     numberOfPumps()            104      (LOC_PUMPS_COUNT)
    /// --------------------------------------------------------------
    /// address     token0                     136      (LOC_VARIABLE)
    /// ...
    /// address     tokenN                     136 + (n-1) * 32
    /// --------------------------------------------------------------
    /// byte        wellFunctionData0          136 + n * 32
    /// ...
    /// byte        wellFunctionDataM          136 + n * 32 + m
    /// --------------------------------------------------------------
    /// address     pump1Address               136 + n * 32 + m
    /// uint256     pump1DataLength            136 + n * 32 + m + 20
    /// byte        pump1Data                  136 + n * 32 + m + 52
    /// ...
    /// ==============================================================

    uint256 private constant LOC_AQUIFER_ADDR = 0;
    uint256 private constant LOC_TOKENS_COUNT = 20; // LOC_AQUIFER_ADDR + PACKED_ADDRESS
    uint256 private constant LOC_WELL_FUNCTION_ADDR = 52; // LOC_TOKENS_COUNT + ONE_WORD
    uint256 private constant LOC_WELL_FUNCTION_DATA_LENGTH = 72; // LOC_WELL_FUNCTION_ADDR + PACKED_ADDRESS;
    uint256 private constant LOC_PUMPS_COUNT = 104; // LOC_WELL_FUNCTION_DATA_LENGTH + ONE_WORD;
    uint256 private constant LOC_VARIABLE = 136; // LOC_PUMPS_COUNT + ONE_WORD;

    function tokens() public pure returns (IERC20[] memory _tokens) {
        _tokens = _getArgIERC20Array(LOC_VARIABLE, numberOfTokens());
    }

    function wellFunction() public pure returns (Call memory _wellFunction) {
        _wellFunction.target = wellFunctionAddress();
        _wellFunction.data = _getArgBytes(
            LOC_VARIABLE + numberOfTokens() * ONE_WORD,
            wellFunctionDataLength()
        );
    }

    function pumps() public pure returns (Call[] memory _pumps) {
        uint256 _numberOfPumps = numberOfPumps();
        if (_numberOfPumps == 0) return _pumps;

        _pumps = new Call[](_numberOfPumps);
        uint256 dataLoc = LOC_VARIABLE + numberOfTokens() * ONE_WORD + wellFunctionDataLength();

        uint256 pumpDataLength;
        for (uint256 i; i < _pumps.length; ++i) {
            _pumps[i].target = _getArgAddress(dataLoc);
            dataLoc += PACKED_ADDRESS;
            pumpDataLength = _getArgUint256(dataLoc);
            dataLoc += ONE_WORD;
            _pumps[i].data = _getArgBytes(dataLoc, pumpDataLength);
            dataLoc += pumpDataLength;
        }
    }

    /**
     * @dev {wellData} is unused in this implementation.
     */
    function wellData() public pure returns (bytes memory) {}

    function aquifer() public pure override returns (address) {
        return _getArgAddress(LOC_AQUIFER_ADDR);
    }

    function well()
        external
        pure
        returns (
            IERC20[] memory _tokens,
            Call memory _wellFunction,
            Call[] memory _pumps,
            bytes memory _wellData,
            address _aquifer
        )
    {
        _tokens = tokens();
        _wellFunction = wellFunction();
        _pumps = pumps();
        _wellData = wellData();
        _aquifer = aquifer();
    }

    //////////////////// WELL DEFINITION: HELPERS ////////////////////

    /**
     * @notice Returns the number of tokens that are tradable in this Well.
     * @dev Length of the `tokens()` array.
     */
    function numberOfTokens() public pure returns (uint256) {
        return _getArgUint256(LOC_TOKENS_COUNT);
    }

    /**
     * @notice Returns the address of the Well Function.
     */
    function wellFunctionAddress() public pure returns (address) {
        return _getArgAddress(LOC_WELL_FUNCTION_ADDR);
    }

    /**
     * @notice Returns the length of the configurable `data` parameter passed during calls to the Well Function.
     */
    function wellFunctionDataLength() public pure returns (uint256) {
        return _getArgUint256(LOC_WELL_FUNCTION_DATA_LENGTH);
    }

    /**
     * @notice Returns the number of Pumps which this Well was initialized with.
     */
    function numberOfPumps() public pure returns (uint256) {
        return _getArgUint256(LOC_PUMPS_COUNT);
    }

    /**
     * @notice Returns address & data used to call the first Pump.
     * @dev Provided as an optimization in the case where {numberOfPumps} returns 1.
     */
    function firstPump() public pure returns (Call memory _pump) {
        uint256 dataLoc = LOC_VARIABLE + numberOfTokens() * ONE_WORD + wellFunctionDataLength();
        _pump.target = _getArgAddress(dataLoc);
        _pump.data = _getArgBytes(
            dataLoc + ONE_WORD_PLUS_PACKED_ADDRESS,
            _getArgUint256(dataLoc + PACKED_ADDRESS)
        );
    }

    //////////////////// SWAP: FROM ////////////////////

    /**
     * @dev MUST revert if a fee on transfer token is used. The requisite check
     * is performed in {_setReserves}.
     */
    function swapFrom(
        IERC20 fromToken,
        IERC20 toToken,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        uint256 deadline
    ) external nonReentrant expire(deadline) returns (uint256 amountOut) {
        fromToken.safeTransferFrom(msg.sender, address(this), amountIn);
        amountOut = _swapFrom(fromToken, toToken, amountIn, minAmountOut, recipient);
    }

    /**
     * @dev Note that `amountOut` is the amount *transferred* by the Well; if a fee
     * is charged on transfers of `toToken`, the amount received by `recipient`
     * will be less than `amountOut`.
     */
    function swapFromFeeOnTransfer(
        IERC20 fromToken,
        IERC20 toToken,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        uint256 deadline
    ) external nonReentrant expire(deadline) returns (uint256 amountOut) {
        amountIn = _safeTransferFromFeeOnTransfer(fromToken, msg.sender, amountIn);
        amountOut = _swapFrom(fromToken, toToken, amountIn, minAmountOut, recipient);
    }

    function _swapFrom(
        IERC20 fromToken,
        IERC20 toToken,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient
    ) internal returns (uint256 amountOut) {
        IERC20[] memory _tokens = tokens();
        (uint256 i, uint256 j) = _getIJ(_tokens, fromToken, toToken);
        uint256[] memory reserves = _updatePumps(_tokens.length);
        uint256 curveSupply = _calcLpTokenSupply(wellFunction(), reserves);
        uint256[] memory pricingReserves = _copyReserves(reserves);
        pricingReserves[i] += PintoWellFeeMath.amountAfterFee(amountIn, swapFeeBps());
        uint256 reserveJBefore = reserves[j];
        uint256 reserveJAfter = _calcReserve(wellFunction(), pricingReserves, j, curveSupply);

        // Note: The rounding approach of the Well function determines whether
        // slippage from imprecision goes to the Well or to the User.
        amountOut = reserveJBefore - reserveJAfter;
        _requireInput(amountIn, amountOut);
        if (amountOut < minAmountOut) {
            revert SlippageOut(amountOut, minAmountOut);
        }

        // Price the trade net of fees, then settle the fee's value into Pinto at
        // this same curve. Fees do not accrue to LP holders (including JIT LPs).
        reserves[i] += amountIn;
        reserves[j] -= amountOut;
        toToken.safeTransfer(recipient, amountOut);
        if (amountIn != 0) _burnFeeToCurve(reserves, curveSupply);
        emit Swap(fromToken, toToken, amountIn, amountOut, recipient);
        _setReserves(_tokens, reserves);
    }

    /**
     * @dev Assumes both tokens incur no fee on transfer.
     */
    function getSwapOut(
        IERC20 fromToken,
        IERC20 toToken,
        uint256 amountIn
    ) external view readOnlyNonReentrant returns (uint256 amountOut) {
        IERC20[] memory _tokens = tokens();
        (uint256 i, uint256 j) = _getIJ(_tokens, fromToken, toToken);
        uint256[] memory reserves = _getReserves(_tokens.length);
        uint256 curveSupply = _calcLpTokenSupply(wellFunction(), reserves);

        reserves[i] += PintoWellFeeMath.amountAfterFee(amountIn, swapFeeBps());

        // underflow is desired; Well Function SHOULD NOT increase reserves of both `i` and `j`
        amountOut = reserves[j] - _calcReserve(wellFunction(), reserves, j, curveSupply);
        _requireInput(amountIn, amountOut);
    }

    /**
     * @notice Fee-free sale of Pinto withdrawn from protocol-validated, qualified Silo deposits.
     * @dev Only the configured Diamond may call. Input is always token zero (Pinto), output
     * is always token one, and proceeds go only back to the Diamond for user settlement.
     * Pull exactly the authorized input; donations are not treated as authorized principal.
     * The protocol, not the Well, verifies grown Stalk and germination.
     * As with ordinary swaps, integer rounding follows the configured Well function.
     */
    function swapPintoFromProtocol(
        uint256 pintoAmountIn,
        uint256 minAmountOut,
        uint256 deadline
    ) external onlyPintoProtocol nonReentrant expire(deadline) returns (uint256 amountOut) {
        IERC20[] memory _tokens = tokens();
        uint256[] memory reserves = _updatePumps(_tokens.length);
        uint256 curveSupply = _calcLpTokenSupply(wellFunction(), reserves);
        reserves[0] += pintoAmountIn;
        amountOut = reserves[1] - _calcReserve(wellFunction(), reserves, 1, curveSupply);
        _requireInput(pintoAmountIn, amountOut);
        if (amountOut < minAmountOut) revert SlippageOut(amountOut, minAmountOut);
        reserves[1] -= amountOut;
        _tokens[0].safeTransferFrom(msg.sender, address(this), pintoAmountIn);
        _tokens[1].safeTransfer(msg.sender, amountOut);
        _setReserves(_tokens, reserves);
        emit Swap(_tokens[0], _tokens[1], pintoAmountIn, amountOut, msg.sender);
    }

    function getSwapPintoFromProtocolOut(
        uint256 pintoAmountIn
    ) external view readOnlyNonReentrant returns (uint256 amountOut) {
        uint256[] memory reserves = _getReserves(numberOfTokens());
        uint256 curveSupply = _calcLpTokenSupply(wellFunction(), reserves);
        reserves[0] += pintoAmountIn;
        amountOut = reserves[1] - _calcReserve(wellFunction(), reserves, 1, curveSupply);
        _requireInput(pintoAmountIn, amountOut);
    }

    //////////////////// SWAP: TO ////////////////////

    /**
     * @dev {swapTo} does not support fee on transfer tokens, and no corresponding
     * "swapToFeeOnTransfer" function is provided as this would require either:
     * (a) inclusion of the fee as a parameter with verification; or
     * (b) iterative transfers which attempts to back-calculate the fee.
     */
    function swapTo(
        IERC20 fromToken,
        IERC20 toToken,
        uint256 maxAmountIn,
        uint256 amountOut,
        address recipient,
        uint256 deadline
    ) external nonReentrant expire(deadline) returns (uint256 amountIn) {
        IERC20[] memory _tokens = tokens();
        (uint256 i, uint256 j) = _getIJ(_tokens, fromToken, toToken);
        uint256[] memory reserves = _updatePumps(_tokens.length);
        uint256 curveSupply = _calcLpTokenSupply(wellFunction(), reserves);

        reserves[j] -= amountOut;
        uint256 reserveIBefore = reserves[i];
        uint256 effectiveAmountIn = _calcReserve(wellFunction(), reserves, i, curveSupply) -
            reserveIBefore;

        amountIn = PintoWellFeeMath.amountBeforeFee(effectiveAmountIn, swapFeeBps());

        if (amountIn > maxAmountIn) {
            revert SlippageIn(amountIn, maxAmountIn);
        }

        reserves[i] = reserveIBefore + amountIn;
        _swapTo(fromToken, toToken, amountIn, amountOut, recipient);
        if (amountIn != 0) _burnFeeToCurve(reserves, curveSupply);
        _setReserves(_tokens, reserves);
    }

    /**
     * @dev Executes token transfers and emits Swap event. Used by {swapTo} to
     * avoid stack too deep errors.
     */
    function _swapTo(
        IERC20 fromToken,
        IERC20 toToken,
        uint256 amountIn,
        uint256 amountOut,
        address recipient
    ) internal {
        _requireInput(amountIn, amountOut);
        fromToken.safeTransferFrom(msg.sender, address(this), amountIn);
        toToken.safeTransfer(recipient, amountOut);
        emit Swap(fromToken, toToken, amountIn, amountOut, recipient);
    }

    /**
     * @dev Assumes both tokens incur no fee on transfer.
     */
    function getSwapIn(
        IERC20 fromToken,
        IERC20 toToken,
        uint256 amountOut
    ) external view readOnlyNonReentrant returns (uint256 amountIn) {
        IERC20[] memory _tokens = tokens();
        (uint256 i, uint256 j) = _getIJ(_tokens, fromToken, toToken);
        uint256[] memory reserves = _getReserves(_tokens.length);
        uint256 curveSupply = _calcLpTokenSupply(wellFunction(), reserves);

        reserves[j] -= amountOut;
        uint256 effectiveAmountIn = _calcReserve(wellFunction(), reserves, i, curveSupply) -
            reserves[i];
        amountIn = PintoWellFeeMath.amountBeforeFee(effectiveAmountIn, swapFeeBps());
        _requireInput(amountIn, amountOut);
    }

    //////////////////// SHIFT ////////////////////

    /**
     * @dev When using Wells for a multi-hop swap in 1 single transaction using a
     * multicall contract like Pipeline, costs can be reduced by "shifting" tokens
     * from one Well to another rather than returning them to the multicall router.
     *
     * Example multi-hop swap: WETH -> DAI -> USDC
     *
     * 1. Using a router without {shift}:
     *  WETH.transfer(sender=0xUSER, recipient=0xROUTER)                     [1]
     *  Call the router, which performs:
     *      Well1.swapFrom(fromToken=WETH, toToken=DAI, recipient=0xROUTER)
     *          WETH.transfer(sender=0xROUTER, recipient=Well1)              [2]
     *          DAI.transfer(sender=Well1, recipient=0xROUTER)               [3]
     *      Well2.swapFrom(fromToken=DAI, toToken=USDC, recipient=0xROUTER)
     *          DAI.transfer(sender=0xROUTER, recipient=Well2)               [4]
     *          USDC.transfer(sender=Well2, recipient=0xROUTER)              [5]
     *  USDC.transfer(sender=0xROUTER, recipient=0xUSER)                     [6]
     *
     *  Note: this could be optimized by configuring the router to deliver
     *  tokens from the last swap directly to the user.
     *
     * 2. Using a router with {shift}:
     *  WETH.transfer(sender=0xUSER, recipient=Well1)                        [1]
     *  Call the router, which performs:
     *      Well1.shift(tokenOut=DAI, recipient=Well2)
     *          DAI.transfer(sender=Well1, recipient=Well2)                  [2]
     *      Well2.shift(tokenOut=USDC, recipient=0xUSER)
     *          USDC.transfer(sender=Well2, recipient=0xUSER)                [3]
     */
    function shift(
        IERC20 tokenOut,
        uint256 minAmountOut,
        address recipient
    ) external nonReentrant returns (uint256 amountOut) {
        IERC20[] memory _tokens = tokens();
        uint256 tokensLength = _tokens.length;
        uint256[] memory storedReserves = _updatePumps(tokensLength);

        uint256[] memory reserves = new uint256[](tokensLength);

        // Use the balances of the pool instead of the stored reserves.
        // If there is a change in token balances relative to the currently
        // stored reserves, the extra tokens can be shifted into `tokenOut`.
        for (uint256 i; i < tokensLength; ++i) {
            reserves[i] = _tokens[i].balanceOf(address(this));
        }
        uint256 j = _getJ(_tokens, tokenOut);
        uint256 curveSupply;
        (amountOut, curveSupply) = _quoteShift(storedReserves, reserves, j);

        if (amountOut >= minAmountOut) {
            tokenOut.safeTransfer(recipient, amountOut);
            reserves[j] -= amountOut;
            if (curveSupply != 0) _burnFeeToCurve(reserves, curveSupply);
            _setReserves(_tokens, reserves);
            emit Shift(reserves, tokenOut, amountOut, recipient);
        } else {
            revert SlippageOut(amountOut, minAmountOut);
        }
    }

    function getShiftOut(
        IERC20 tokenOut
    ) external view readOnlyNonReentrant returns (uint256 amountOut) {
        IERC20[] memory _tokens = tokens();
        uint256 tokensLength = _tokens.length;
        uint256[] memory storedReserves = _getReserves(tokensLength);
        uint256[] memory reserves = new uint256[](tokensLength);
        for (uint256 i; i < tokensLength; ++i) {
            reserves[i] = _tokens[i].balanceOf(address(this));
        }

        (amountOut, ) = _quoteShift(storedReserves, reserves, _getJ(_tokens, tokenOut));
    }

    /**
     * @dev Output for shifting the Well's unsynced balances into token `j`. When no non-output
     * token balance exceeds its stored reserve nothing was swapped in, so return only token `j`'s
     * own excess with `curveSupply = 0` (no fee burn) instead of paying out curve rounding.
     * When gross non-output surplus exists but rounds entirely to zero after fees, revert so
     * fee-zeroed dust cannot enter the curve inverse or extract stored reserves.
     */
    function _quoteShift(
        uint256[] memory storedReserves,
        uint256[] memory balances,
        uint256 j
    ) private view returns (uint256 amountOut, uint256 curveSupply) {
        if (!_hasInputIncrease(storedReserves, balances, j)) {
            return (balances[j] > storedReserves[j] ? balances[j] - storedReserves[j] : 0, 0);
        }
        uint256[] memory pricingReserves = PintoWellFeeMath.shiftPricingReserves(
            storedReserves,
            balances,
            j,
            swapFeeBps()
        );
        if (!_hasInputIncrease(storedReserves, pricingReserves, j)) {
            revert ZeroInputForOutput();
        }
        curveSupply = _calcLpTokenSupply(wellFunction(), storedReserves);
        amountOut = balances[j] - _calcReserve(wellFunction(), pricingReserves, j, curveSupply);
    }

    //////////////////// ADD LIQUIDITY ////////////////////

    function addLiquidity(
        uint256[] memory tokenAmountsIn,
        uint256 minLpAmountOut,
        address recipient,
        uint256 deadline
    ) external nonReentrant expire(deadline) returns (uint256 lpAmountOut) {
        lpAmountOut = _addLiquidity(tokenAmountsIn, minLpAmountOut, recipient, false, true);
    }

    function addLiquidityFeeOnTransfer(
        uint256[] memory tokenAmountsIn,
        uint256 minLpAmountOut,
        address recipient,
        uint256 deadline
    ) external nonReentrant expire(deadline) returns (uint256 lpAmountOut) {
        lpAmountOut = _addLiquidity(tokenAmountsIn, minLpAmountOut, recipient, true, true);
    }

    /**
     * @dev Gas optimization: {IWell.AddLiquidity} is emitted even if `lpAmountOut` is 0.
     */
    function _addLiquidity(
        uint256[] memory tokenAmountsIn,
        uint256 minLpAmountOut,
        address recipient,
        bool feeOnTransfer,
        bool chargeImbalanceFee
    ) internal returns (uint256 lpAmountOut) {
        IERC20[] memory _tokens = tokens();
        uint256 tokensLength = _tokens.length;
        if (tokenAmountsIn.length != tokensLength) revert InvalidTokens();
        uint256[] memory reserves = _updatePumps(tokensLength);
        uint256[] memory startingReserves = _copyReserves(reserves);

        uint256 _tokenAmountIn;
        if (feeOnTransfer) {
            for (uint256 i; i < tokensLength; ++i) {
                _tokenAmountIn = tokenAmountsIn[i];
                if (_tokenAmountIn == 0) continue;
                _tokenAmountIn = _safeTransferFromFeeOnTransfer(
                    _tokens[i],
                    msg.sender,
                    _tokenAmountIn
                );
                reserves[i] += _tokenAmountIn;
                tokenAmountsIn[i] = _tokenAmountIn;
            }
        } else {
            for (uint256 i; i < tokensLength; ++i) {
                _tokenAmountIn = tokenAmountsIn[i];
                if (_tokenAmountIn == 0) continue;
                _tokens[i].safeTransferFrom(msg.sender, address(this), _tokenAmountIn);
                reserves[i] += _tokenAmountIn;
            }
        }

        lpAmountOut = _getAddLiquidityLpOut(
            startingReserves,
            tokenAmountsIn,
            reserves,
            chargeImbalanceFee
        );
        if (lpAmountOut < minLpAmountOut) {
            revert SlippageOut(lpAmountOut, minLpAmountOut);
        }

        _settleAddFee(startingReserves, reserves, lpAmountOut);
        _mint(recipient, lpAmountOut);
        _setReserves(_tokens, reserves);
        emit AddLiquidity(tokenAmountsIn, lpAmountOut, recipient);
    }

    function _getAddLiquidityLpOut(
        uint256[] memory startingReserves,
        uint256[] memory tokenAmountsIn,
        uint256[] memory endingReserves,
        bool chargeImbalanceFee
    ) private view returns (uint256 lpAmountOut) {
        uint256 tokenSupply = totalSupply();
        uint256 curveSupplyBefore = tokenSupply == 0
            ? 0
            : _calcLpTokenSupply(wellFunction(), startingReserves);
        uint256[] memory pricingReserves = chargeImbalanceFee
            ? PintoWellFeeMath.liquidityAddPricingReserves(
                startingReserves,
                tokenAmountsIn,
                tokenSupply,
                swapFeeBps()
            )
            : endingReserves;
        lpAmountOut = PintoWellFeeMath.lpFromCurveGrowth(
            tokenSupply,
            curveSupplyBefore,
            _calcLpTokenSupply(wellFunction(), pricingReserves)
        );
    }

    /**
     * @dev Assumes that no tokens involved incur a fee on transfer.
     */
    function getAddLiquidityOut(
        uint256[] memory tokenAmountsIn
    ) external view readOnlyNonReentrant returns (uint256 lpAmountOut) {
        IERC20[] memory _tokens = tokens();
        uint256 tokensLength = _tokens.length;
        if (tokenAmountsIn.length != tokensLength) revert InvalidTokens();
        uint256[] memory reserves = _getReserves(tokensLength);
        uint256 currentSupply = totalSupply();
        uint256 curveSupplyBefore = currentSupply == 0
            ? 0
            : _calcLpTokenSupply(wellFunction(), reserves);
        uint256[] memory pricingReserves = PintoWellFeeMath.liquidityAddPricingReserves(
            reserves,
            tokenAmountsIn,
            currentSupply,
            swapFeeBps()
        );
        lpAmountOut = PintoWellFeeMath.lpFromCurveGrowth(
            currentSupply,
            curveSupplyBefore,
            _calcLpTokenSupply(wellFunction(), pricingReserves)
        );
    }

    /**
     * @notice Fee-free reference quote retained for analysis and backward-compatible readers.
     * @dev There is no exempt add/sync execution route; public Convert quotes use getAddLiquidityOut.
     */
    function getAddPintoLiquidityFromProtocolOut(
        uint256 pintoAmountIn
    ) external view readOnlyNonReentrant returns (uint256 lpAmountOut) {
        uint256[] memory reserves = _getReserves(numberOfTokens());
        uint256 tokenSupply = totalSupply();
        uint256 curveSupplyBefore = tokenSupply == 0
            ? 0
            : _calcLpTokenSupply(wellFunction(), reserves);
        reserves[0] += pintoAmountIn;
        lpAmountOut = PintoWellFeeMath.lpFromCurveGrowth(
            tokenSupply,
            curveSupplyBefore,
            _calcLpTokenSupply(wellFunction(), reserves)
        );
    }

    //////////////////// REMOVE LIQUIDITY: BALANCED ////////////////////

    function removeLiquidity(
        uint256 lpAmountIn,
        uint256[] calldata minTokenAmountsOut,
        address recipient,
        uint256 deadline
    ) external nonReentrant expire(deadline) returns (uint256[] memory tokenAmountsOut) {
        IERC20[] memory _tokens = tokens();
        uint256 tokensLength = _tokens.length;
        uint256[] memory reserves = _updatePumps(tokensLength);

        tokenAmountsOut = _calcLPTokenUnderlying(
            wellFunction(),
            lpAmountIn,
            reserves,
            totalSupply()
        );
        PintoWellFlow.markProportionalExit();
        _burn(msg.sender, lpAmountIn);
        uint256 _tokenAmountOut;
        for (uint256 i; i < tokensLength; ++i) {
            _tokenAmountOut = tokenAmountsOut[i];
            if (_tokenAmountOut < minTokenAmountsOut[i]) {
                revert SlippageOut(_tokenAmountOut, minTokenAmountsOut[i]);
            }
            _tokens[i].safeTransfer(recipient, _tokenAmountOut);
            reserves[i] -= _tokenAmountOut;
        }

        _setReserves(_tokens, reserves);
        emit RemoveLiquidity(lpAmountIn, tokenAmountsOut, recipient);
    }

    function getRemoveLiquidityOut(
        uint256 lpAmountIn
    ) external view readOnlyNonReentrant returns (uint256[] memory tokenAmountsOut) {
        IERC20[] memory _tokens = tokens();
        uint256[] memory reserves = _getReserves(_tokens.length);
        uint256 lpTokenSupply = totalSupply();

        tokenAmountsOut = _calcLPTokenUnderlying(
            wellFunction(),
            lpAmountIn,
            reserves,
            lpTokenSupply
        );
    }

    //////////////////// REMOVE LIQUIDITY: ONE TOKEN ////////////////////

    function removeLiquidityOneToken(
        uint256 lpAmountIn,
        IERC20 tokenOut,
        uint256 minTokenAmountOut,
        address recipient,
        uint256 deadline
    ) external nonReentrant expire(deadline) returns (uint256 tokenAmountOut) {
        IERC20[] memory _tokens = tokens();
        uint256[] memory reserves = _updatePumps(_tokens.length);
        uint256 j = _getJ(_tokens, tokenOut);
        uint256 targetCurve = PintoWellFeeMath.curveSupplyAfterLpBurn(
            _calcLpTokenSupply(wellFunction(), reserves),
            totalSupply(),
            lpAmountIn
        );

        tokenAmountOut = PintoWellFeeMath.amountAfterFee(
            _getRemoveLiquidityOneTokenOut(lpAmountIn, j, reserves),
            swapFeeBps()
        );
        if (tokenAmountOut < minTokenAmountOut) {
            revert SlippageOut(tokenAmountOut, minTokenAmountOut);
        }

        _burn(msg.sender, lpAmountIn);
        tokenOut.safeTransfer(recipient, tokenAmountOut);

        reserves[j] -= tokenAmountOut;
        if (lpAmountIn != 0) _burnFeeToCurve(reserves, targetCurve);
        _setReserves(_tokens, reserves);
        emit RemoveLiquidityOneToken(lpAmountIn, tokenOut, tokenAmountOut, recipient);
    }

    /**
     * @notice Removes Pinto for protocol-validated Silo settlement without charging the implicit-swap fee.
     * @dev The output token and recipient cannot be selected by the caller: token zero is the
     * configured Pinto token and all output returns to the protocol for Silo settlement.
     * The protocol checks either Convert eligibility or the grown-Stalk redemption threshold;
     * the Well never accepts a caller-supplied exemption flag or trusts wallet holding time.
     */
    function removePintoLiquidityFromProtocol(
        uint256 lpAmountIn,
        uint256 minPintoAmountOut,
        uint256 deadline
    ) external returns (uint256 pintoAmountOut) {
        return _removeLiquidityFromProtocol(lpAmountIn, minPintoAmountOut, deadline, 0);
    }

    /// @notice Fee-free paired-token exit for protocol-validated qualified Silo LP deposits.
    /// @dev Fixed token one and protocol recipient; ordinary wallet exits still pay the fee.
    function removePairedLiquidityFromProtocol(
        uint256 lpAmountIn,
        uint256 minAmountOut,
        uint256 deadline
    ) external returns (uint256 amountOut) {
        return _removeLiquidityFromProtocol(lpAmountIn, minAmountOut, deadline, 1);
    }

    function _removeLiquidityFromProtocol(
        uint256 lpAmountIn,
        uint256 minAmountOut,
        uint256 deadline,
        uint256 j
    ) private onlyPintoProtocol nonReentrant expire(deadline) returns (uint256 amountOut) {
        IERC20[] memory _tokens = tokens();
        uint256[] memory reserves = _updatePumps(_tokens.length);
        amountOut = _getRemoveLiquidityOneTokenOut(lpAmountIn, j, reserves);
        if (amountOut < minAmountOut) revert SlippageOut(amountOut, minAmountOut);
        _burn(msg.sender, lpAmountIn);
        IERC20 tokenOut = _tokens[j];
        tokenOut.safeTransfer(msg.sender, amountOut);
        reserves[j] -= amountOut;
        _setReserves(_tokens, reserves);
        emit RemoveLiquidityOneToken(lpAmountIn, tokenOut, amountOut, msg.sender);
    }

    function getRemovePairedLiquidityFromProtocolOut(
        uint256 lpAmountIn
    ) external view readOnlyNonReentrant returns (uint256 amountOut) {
        return _getRemoveLiquidityOneTokenOut(lpAmountIn, 1, _getReserves(numberOfTokens()));
    }

    function getRemoveLiquidityOneTokenOut(
        uint256 lpAmountIn,
        IERC20 tokenOut
    ) external view readOnlyNonReentrant returns (uint256 tokenAmountOut) {
        IERC20[] memory _tokens = tokens();
        uint256[] memory reserves = _getReserves(_tokens.length);
        tokenAmountOut = PintoWellFeeMath.amountAfterFee(
            _getRemoveLiquidityOneTokenOut(lpAmountIn, _getJ(_tokens, tokenOut), reserves),
            swapFeeBps()
        );
    }

    function getRemovePintoLiquidityFromProtocolOut(
        uint256 lpAmountIn
    ) external view readOnlyNonReentrant returns (uint256 pintoAmountOut) {
        uint256[] memory reserves = _getReserves(numberOfTokens());
        pintoAmountOut = _getRemoveLiquidityOneTokenOut(lpAmountIn, 0, reserves);
    }

    /**
     * @dev Shared logic for removing a single token from liquidity.
     * Calculates change in reserve `j` given a change in LP token supply.
     *
     * Note: `lpAmountIn` is the amount of LP the user is burning in exchange
     * for some amount of token `j`.
     */
    function _getRemoveLiquidityOneTokenOut(
        uint256 lpAmountIn,
        uint256 j,
        uint256[] memory reserves
    ) private view returns (uint256 tokenAmountOut) {
        Call memory functionCall = wellFunction();
        uint256 tokenSupply = totalSupply();
        uint256 curveSupplyBefore = _calcLpTokenSupply(functionCall, reserves);
        uint256 curveSupplyAfter = PintoWellFeeMath.curveSupplyAfterLpBurn(
            curveSupplyBefore,
            tokenSupply,
            lpAmountIn
        );
        uint256 newReserveJ = _calcReserve(functionCall, reserves, j, curveSupplyAfter);
        tokenAmountOut = reserves[j] - newReserveJ;
        _requireInput(lpAmountIn, tokenAmountOut);
    }

    //////////// REMOVE LIQUIDITY: IMBALANCED ////////////

    function removeLiquidityImbalanced(
        uint256 maxLpAmountIn,
        uint256[] calldata tokenAmountsOut,
        address recipient,
        uint256 deadline
    ) external nonReentrant expire(deadline) returns (uint256 lpAmountIn) {
        IERC20[] memory _tokens = tokens();
        uint256 tokensLength = _tokens.length;
        uint256[] memory reserves = _updatePumps(tokensLength);

        uint256 _tokenAmountOut;
        for (uint256 i; i < tokensLength; ++i) {
            _tokenAmountOut = tokenAmountsOut[i];
            _tokens[i].safeTransfer(recipient, _tokenAmountOut);
            reserves[i] -= _tokenAmountOut;
        }

        uint256 tokenSupply = totalSupply();
        uint256 curveSupplyBefore = _calcLpTokenSupply(wellFunction(), _getReserves(tokensLength));
        // Scoped to avoid stack too deep.
        {
            uint256 curveLpAmountIn = PintoWellFeeMath.lpFromCurveContraction(
                tokenSupply,
                curveSupplyBefore,
                _calcLpTokenSupply(wellFunction(), reserves)
            );
            lpAmountIn = PintoWellFeeMath.amountBeforeFee(curveLpAmountIn, swapFeeBps());
        }
        // Two-token Well: the OR is non-zero exactly when some output is.
        _requireInput(lpAmountIn, tokenAmountsOut[0] | tokenAmountsOut[1]);
        if (lpAmountIn > maxLpAmountIn) {
            revert SlippageIn(lpAmountIn, maxLpAmountIn);
        }
        _burn(msg.sender, lpAmountIn);

        if (lpAmountIn != 0) {
            _burnFeeToCurve(
                reserves,
                PintoWellFeeMath.curveSupplyAfterLpBurn(curveSupplyBefore, tokenSupply, lpAmountIn)
            );
        }
        _setReserves(_tokens, reserves);
        emit RemoveLiquidity(lpAmountIn, tokenAmountsOut, recipient);
    }

    function getRemoveLiquidityImbalancedIn(
        uint256[] calldata tokenAmountsOut
    ) external view readOnlyNonReentrant returns (uint256 lpAmountIn) {
        IERC20[] memory _tokens = tokens();
        uint256 tokensLength = _tokens.length;
        uint256[] memory reserves = _getReserves(tokensLength);
        uint256 tokenSupply = totalSupply();
        uint256 curveSupplyBefore = _calcLpTokenSupply(wellFunction(), reserves);
        for (uint256 i; i < tokensLength; ++i) {
            reserves[i] -= tokenAmountsOut[i];
        }
        uint256 curveLpAmountIn = PintoWellFeeMath.lpFromCurveContraction(
            tokenSupply,
            curveSupplyBefore,
            _calcLpTokenSupply(wellFunction(), reserves)
        );
        lpAmountIn = PintoWellFeeMath.amountBeforeFee(curveLpAmountIn, swapFeeBps());
        _requireInput(lpAmountIn, tokenAmountsOut[0] | tokenAmountsOut[1]);
    }

    //////////////////// RESERVES ////////////////////

    /**
     * @dev Can be used in a multicall to add liquidity similar to how `shift` can be used to swap.
     * See {shift} for examples of how to use in a multicall.
     */
    function sync(
        address recipient,
        uint256 minLpAmountOut
    ) external nonReentrant returns (uint256 lpAmountOut) {
        IERC20[] memory _tokens = tokens();
        uint256 tokensLength = _tokens.length;
        uint256[] memory startingReserves = _updatePumps(tokensLength);
        uint256[] memory reserves = new uint256[](tokensLength);
        for (uint256 i; i < tokensLength; ++i) {
            reserves[i] = _tokens[i].balanceOf(address(this));
        }
        uint256 oldTokenSupply = totalSupply();
        uint256 curveSupplyBefore = oldTokenSupply == 0
            ? 0
            : _calcLpTokenSupply(wellFunction(), startingReserves);
        // Caller identity and the shape of unsynced balances never grant a fee exemption.
        uint256[] memory pricingReserves = PintoWellFeeMath.syncPricingReserves(
            startingReserves,
            reserves,
            oldTokenSupply,
            swapFeeBps()
        );
        lpAmountOut = PintoWellFeeMath.lpFromCurveGrowth(
            oldTokenSupply,
            curveSupplyBefore,
            _calcLpTokenSupply(wellFunction(), pricingReserves)
        );
        _settleAddFee(startingReserves, reserves, lpAmountOut);
        if (lpAmountOut > 0) _mint(recipient, lpAmountOut);

        if (lpAmountOut < minLpAmountOut) {
            revert SlippageOut(lpAmountOut, minLpAmountOut);
        }

        _setReserves(_tokens, reserves);
        emit Sync(reserves, lpAmountOut, recipient);
    }

    function getSyncOut() external view readOnlyNonReentrant returns (uint256 lpAmountOut) {
        IERC20[] memory _tokens = tokens();
        uint256 tokensLength = _tokens.length;
        uint256[] memory startingReserves = _getReserves(tokensLength);
        uint256[] memory reserves = new uint256[](tokensLength);
        for (uint256 i; i < tokensLength; ++i) {
            reserves[i] = _tokens[i].balanceOf(address(this));
        }

        uint256 oldTokenSupply = totalSupply();
        uint256 curveSupplyBefore = oldTokenSupply == 0
            ? 0
            : _calcLpTokenSupply(wellFunction(), startingReserves);
        uint256[] memory pricingReserves = PintoWellFeeMath.syncPricingReserves(
            startingReserves,
            reserves,
            oldTokenSupply,
            swapFeeBps()
        );
        lpAmountOut = PintoWellFeeMath.lpFromCurveGrowth(
            oldTokenSupply,
            curveSupplyBefore,
            _calcLpTokenSupply(wellFunction(), pricingReserves)
        );
    }

    /**
     * @dev Transfer excess tokens held by the Well to `recipient`.
     */
    function skim(address recipient) external nonReentrant returns (uint256[] memory skimAmounts) {
        IERC20[] memory _tokens = tokens();
        uint256 tokensLength = _tokens.length;
        uint256[] memory reserves = _getReserves(tokensLength);
        skimAmounts = new uint256[](tokensLength);
        for (uint256 i; i < tokensLength; ++i) {
            skimAmounts[i] = _tokens[i].balanceOf(address(this)) - reserves[i];
            if (skimAmounts[i] > 0) {
                _tokens[i].safeTransfer(recipient, skimAmounts[i]);
            }
        }
    }

    function getReserves() external view readOnlyNonReentrant returns (uint256[] memory reserves) {
        reserves = _getReserves(numberOfTokens());
    }

    /**
     * @dev Gets the Well's token reserves by reading from byte storage.
     */
    function _getReserves(
        uint256 _numberOfTokens
    ) internal view returns (uint256[] memory reserves) {
        reserves = LibWellBytes.readUint128(RESERVES_STORAGE_SLOT, _numberOfTokens);
    }

    /**
     * @dev Checks that the balance of each ERC-20 token is >= the reserves and
     * sets the Well's reserves of each token by writing to byte storage.
     */
    function _setReserves(IERC20[] memory _tokens, uint256[] memory reserves) internal {
        // Keep validation, flow recording and storage atomic in the existing linked
        // library, leaving deployment headroom in the UUPS Well implementation.
        PintoWellFlow.commitReserves(RESERVES_STORAGE_SLOT, _tokens, reserves, totalSupply());
    }

    //////////////////// INTERNAL: UPDATE PUMPS ////////////////////

    /**
     * @dev Fetches the current token reserves of the Well and updates the Pumps.
     * Typically called before an operation that modifies the Well's reserves.
     */
    function _updatePumps(uint256 _numberOfTokens) internal returns (uint256[] memory reserves) {
        reserves = _getReserves(_numberOfTokens);

        PintoWellFlow.begin(totalSupply());

        uint256 _numberOfPumps = numberOfPumps();
        if (_numberOfPumps == 0) {
            return reserves;
        }

        // gas optimization: avoid looping if there is only one pump
        if (_numberOfPumps == 1) {
            Call memory _pump = firstPump();
            // Don't revert if the update call fails.
            try IPump(_pump.target).update(reserves, _pump.data) {} catch {
                // ignore reversion. If an external shutoff mechanism is added to a Pump, it could be called here.
            }
        } else {
            Call[] memory _pumps = pumps();
            for (uint256 i; i < _pumps.length; ++i) {
                // Don't revert if the update call fails.
                try IPump(_pumps[i].target).update(reserves, _pumps[i].data) {} catch {
                    // ignore reversion. If an external shutoff mechanism is added to a Pump, it could be called here.
                }
            }
        }
    }

    //////////////////// INTERNAL: WELL FUNCTION INTERACTION ////////////////////

    /**
     * @dev Curve results are floored to token units, so a quote can round a required input
     * down to zero or pay a unit for nothing. Zero input (tokens or LP) may only buy zero
     * output. Zero-for-zero calls still succeed, and {shift} with nothing paid in is a no-op
     * (see {_quoteShift}).
     */
    function _requireInput(uint256 amountIn, uint256 amountOut) private pure {
        if (amountIn == 0 && amountOut != 0) revert ZeroInputForOutput();
    }

    /// @dev True when at least one non-output token balance exceeds its stored reserve.
    function _hasInputIncrease(
        uint256[] memory storedReserves,
        uint256[] memory balances,
        uint256 j
    ) private pure returns (bool) {
        for (uint256 i; i < balances.length; ++i) {
            if (i != j && balances[i] > storedReserves[i]) return true;
        }
        return false;
    }

    /**
     * @dev Converts the withheld fee to Pinto on the same curve, then burns it.
     * We preserve the target invariant (rounded in LPs' favor), so an LP cannot
     * reclaim the fee by holding or flash-minting liquidity. No external router,
     * delayed fee inventory, or permissionless burn-price execution is involved.
     * The only burnable asset supported at token zero is the canonical Pinto.
     */
    function _burnFeeToCurve(uint256[] memory reserves, uint256 targetCurve) private {
        uint256 remainingPinto = _calcReserve(wellFunction(), reserves, 0, targetCurve);
        // Curve rounding may leave a dust surplus. Never take value owed to LPs.
        if (remainingPinto >= reserves[0]) return;
        uint256 amount = reserves[0] - remainingPinto;
        reserves[0] = remainingPinto;
        IPintoBurnable(address(pintoToken())).burn(amount);
        emit PintoFeeBurned(amount);
    }

    function _settleAddFee(
        uint256[] memory startingReserves,
        uint256[] memory endingReserves,
        uint256 lpAmountOut
    ) private {
        uint256 tokenSupply = totalSupply();
        if (tokenSupply == 0) return;
        // A no-op sync (including upgrade oracle resets) has no fee to settle.
        // Stable2's invariant round trip can otherwise burn one Pinto base unit
        // on every sync, even though no liquidity was added or removed.
        if (startingReserves[0] == endingReserves[0] && startingReserves[1] == endingReserves[1])
            return;
        _burnFeeToCurve(
            endingReserves,
            PintoWellFeeMath.curveSupplyAfterLpMint(
                _calcLpTokenSupply(wellFunction(), startingReserves),
                tokenSupply,
                lpAmountOut
            )
        );
    }

    /**
     * @dev Calculates the LP token supply given a list of `reserves` using the
     * provided `_wellFunction`. Wraps {IWellFunction.calcLpTokenSupply}.
     *
     * The Well function is passed as a parameter to minimize gas in instances
     * where it is called multiple times in one transaction.
     */
    function _calcLpTokenSupply(
        Call memory _wellFunction,
        uint256[] memory reserves
    ) internal view returns (uint256 lpTokenSupply) {
        lpTokenSupply = IWellFunction(_wellFunction.target).calcLpTokenSupply(
            reserves,
            _wellFunction.data
        );
    }

    /**
     * @dev Calculates the `j`th reserve given a list of `reserves` and `lpTokenSupply`
     * using the provided `_wellFunction`. Wraps {IWellFunction.calcReserve}.
     *
     * The Well function is passed as a parameter to minimize gas in instances
     * where it is called multiple times in one transaction.
     */
    function _calcReserve(
        Call memory _wellFunction,
        uint256[] memory reserves,
        uint256 j,
        uint256 lpTokenSupply
    ) internal view returns (uint256 reserve) {
        reserve = IWellFunction(_wellFunction.target).calcReserve(
            reserves,
            j,
            lpTokenSupply,
            _wellFunction.data
        );
    }

    /**
     * @dev Calculates the amount of tokens that underly a given amount of LP tokens
     * Wraps {IWellFunction.calcLPTokenAmount}.
     *
     * Used to determine the how many tokens to send to a user when they remove LP.
     *
     * The Well function is passed as a parameter to minimize gas in instances
     * where it is called multiple times in one transaction.
     */
    function _calcLPTokenUnderlying(
        Call memory _wellFunction,
        uint256 lpTokenAmount,
        uint256[] memory reserves,
        uint256 lpTokenSupply
    ) internal view returns (uint256[] memory tokenAmounts) {
        tokenAmounts = IWellFunction(_wellFunction.target).calcLPTokenUnderlying(
            lpTokenAmount,
            reserves,
            lpTokenSupply,
            _wellFunction.data
        );
    }

    //////////////////// INTERNAL: WELL TOKEN INDEXING ////////////////////

    /**
     * @dev Returns the indices of `iToken` and `jToken` in `_tokens`.
     * Reverts if either token is not in `_tokens`.
     * Reverts if `iToken` and `jToken` are the same.
     */
    function _getIJ(
        IERC20[] memory _tokens,
        IERC20 iToken,
        IERC20 jToken
    ) internal pure returns (uint256 i, uint256 j) {
        bool foundOne;
        for (uint256 k; k < _tokens.length; ++k) {
            if (iToken == _tokens[k]) {
                i = k;
                if (foundOne) return (i, j);
                foundOne = true;
            } else if (jToken == _tokens[k]) {
                j = k;
                if (foundOne) return (i, j);
                foundOne = true;
            }
        }
        revert InvalidTokens();
    }

    /**
     * @dev Returns the index of `jToken` in `_tokens`. Reverts if `jToken` is
     * not in `_tokens`.
     *
     * If `_tokens` contains multiple instances of `jToken`, this will return
     * the first one. A {Well} with duplicate tokens has been misconfigured.
     */
    function _getJ(IERC20[] memory _tokens, IERC20 jToken) internal pure returns (uint256 j) {
        for (j; j < _tokens.length; ++j) {
            if (jToken == _tokens[j]) {
                return j;
            }
        }
        revert InvalidTokens();
    }

    //////////////////// INTERNAL: LP-RETAINED FEE ////////////////////

    function _copyReserves(
        uint256[] memory reserves
    ) internal pure returns (uint256[] memory copied) {
        copied = new uint256[](reserves.length);
        for (uint256 i; i < reserves.length; ++i) copied[i] = reserves[i];
    }

    //////////////////// INTERNAL: TRANSFER HELPERS ////////////////////

    /**
     * @dev Calculates the change in token balance of the Well across a transfer.
     * Used when a fee might be incurred during safeTransferFrom.
     */
    function _safeTransferFromFeeOnTransfer(
        IERC20 token,
        address from,
        uint256 amount
    ) internal returns (uint256 amountTransferred) {
        uint256 balanceBefore = token.balanceOf(address(this));
        token.safeTransferFrom(from, address(this), amount);
        amountTransferred = token.balanceOf(address(this)) - balanceBefore;
    }

    //////////////////// INTERNAL: EXPIRY ////////////////////

    /**
     * @dev Reverts if the deadline has passed.
     */
    modifier expire(uint256 deadline) {
        if (block.timestamp > deadline) {
            revert Expired();
        }
        _;
    }

    //////////////////// INTERNAL: Read Only Reentrancy ////////////////////

    /**
     * @dev Reverts if the reentrncy guard has been entered.
     */
    modifier readOnlyNonReentrant() {
        // Use the same error as `ReentrancyGuardUpgradeable` instead of using a custom error for consistency.
        require(!_reentrancyGuardEntered(), "ReentrancyGuard: reentrant call");
        _;
    }
}
