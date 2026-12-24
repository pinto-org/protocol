// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {LibTransfer} from "contracts/libraries/Token/LibTransfer.sol";

/// @notice A deposit-history exemption, not a wallet-age or universal swap exemption.
interface ISiloRedemption {
    error SiloRedemptionAlreadyInitialized();
    error SiloRedemptionNotInitialized();
    error SiloRedemptionInvalidEmaSeasons();
    error SiloRedemptionInvalidWell(address well);
    error SiloRedemptionInvalidBatch();
    error SiloRedemptionIneligibleDeposit(int96 stem);
    error SiloRedemptionExpired();
    error SiloRedemptionBalanceMismatch();

    event SiloRedemptionEmaConfigured(uint16 seasons);
    event SiloRedemptionEmaUpdated(
        uint32 indexed season,
        uint128 meanScaled,
        uint16 seasons,
        uint96 threshold
    );
    event SiloRedemptionInitialized(uint96 minGrownStalkPerBdv, uint32 season);
    event SiloDepositsRedeemed(
        address indexed account,
        address indexed well,
        uint256 lpAmount,
        uint256 pintoAmount,
        LibTransfer.To mode
    );
    event SiloDepositsRedeemedToPairedToken(
        address indexed account,
        address indexed well,
        address indexed tokenOut,
        uint256 lpAmount,
        uint256 amountOut,
        LibTransfer.To mode
    );
    event SiloPintoDepositsSwapped(
        address indexed account,
        address indexed well,
        address indexed tokenOut,
        uint256 pintoAmount,
        uint256 amountOut,
        LibTransfer.To mode
    );

    function getSiloRedemptionPolicy()
        external
        view
        returns (uint96 minGrownStalkPerBdv, uint32 initializedSeason);
    function configureSiloRedemptionEma(uint16 seasons) external payable;
    function getSiloRedemptionEmaState()
        external
        view
        returns (
            uint128 meanScaled,
            uint16 activeSeasons,
            uint16 configuredSeasons,
            uint32 lastSeason
        );
    function isSiloRedemptionWell(address well) external view returns (bool);

    /// @dev Stems must be strictly increasing. All selected portions must qualify.
    function getRedeemDepositsToPintoOut(
        address account,
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts
    ) external view returns (uint256 pintoAmountOut);

    /// @dev Pays only the caller (or Tractor publisher), externally or to their internal balance.
    function redeemDepositsToPinto(
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts,
        uint256 minPintoAmountOut,
        uint256 deadline,
        LibTransfer.To mode
    ) external payable returns (uint256 pintoAmountOut);

    /// @notice Fee-free redemption of qualified LP into the Well's non-Pinto token.
    /// @dev Same deposit-history requirements as redeemDepositsToPinto; fixed caller/publisher recipient.
    function redeemDepositsToPairedToken(
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts,
        uint256 minAmountOut,
        uint256 deadline,
        LibTransfer.To mode
    ) external payable returns (uint256 amountOut);

    function getRedeemDepositsToPairedTokenOut(
        address account,
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts
    ) external view returns (address tokenOut, uint256 amountOut);

    /// @notice Sell qualified pure-Pinto deposits for the selected Well's paired token.
    /// @dev Uses the shared Pinto-and-LP Seed-rate EMA threshold, not 24 Seasons of Pinto growth.
    function swapPintoDeposits(
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts,
        uint256 minAmountOut,
        uint256 deadline,
        LibTransfer.To mode
    ) external payable returns (uint256 amountOut);

    function getSwapPintoDepositsOut(
        address account,
        address well,
        int96[] calldata stems,
        uint256[] calldata amounts
    ) external view returns (address tokenOut, uint256 amountOut);
}
