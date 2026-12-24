// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

// Hard limits for the experimental bounded-hourly policy; not a claim of audit completion.
uint256 constant AUTO_CONVERT_BPS = 10_000;
uint256 constant AUTO_CONVERT_OBSERVATION_INTERVAL_TOLERANCE = 15 minutes;
uint256 constant AUTO_CONVERT_OBSERVATION_AGE = 75 minutes;
uint256 constant AUTO_CONVERT_MAX_WELLS = 5;
// A newly admitted Well may steer by EMA direction for at most this many Season periods. Its
// first valid completed TWA normally lands by the second Sunrise; after this window a Well that
// still has none is treated like any Well with an invalid observation.
uint256 constant AUTO_CONVERT_BOOTSTRAP_PERIODS = 3;
uint256 constant AUTO_CONVERT_MAX_POSITIONS = 16;
uint256 constant AUTO_CONVERT_MAX_POSITIONS_PER_WELL = 16;
// Default minimum crate value (USD, 6 decimals) until governance configures one. Crates worth less
// never convert, even after a Well's cycle floor releases. Revalued in native LP units per Well at
// converting Sunrise boundary refreshes, and at cycle start/reset or membership changes.
uint256 constant AUTO_CONVERT_DEFAULT_MIN_POSITION_VALUE_USD = 10e6;
// Automatic execution shares Sunrise's bounded child-gas allowance. Keep its window
// bounded to twelve positions; incomplete selections trim existing prefixes by
// forward price completion without reserving capacity or selecting again.
// Each position costs 32 units; Flood/rain catch-up adds 3 units per current/former
// Soppable Well once per owner. New-node scanning is separately bounded per Well.
uint256 constant AUTO_CONVERT_MAX_AUTOMATIC_POSITIONS = 12;
uint256 constant AUTO_CONVERT_AUTOMATIC_POSITION_UNITS = 32;
uint256 constant AUTO_CONVERT_AUTOMATIC_WINDOW_UNITS = AUTO_CONVERT_MAX_AUTOMATIC_POSITIONS *
    AUTO_CONVERT_AUTOMATIC_POSITION_UNITS;
// Admission retains the historical eleven-position budget independently of selection capacity.
uint256 constant AUTO_CONVERT_FLOOD_ADMISSION_UNITS = 352;
uint256 constant AUTO_CONVERT_CATCHUP_UNITS_PER_SOPPABLE_WELL = 3;
// Keep new-node work small inside each automatic selection pass. Persistent
// pre-child maintenance advances this many nodes per Well even when conversion
// defers; explicit permissionless maintenance can still scan 64 at a time.
uint256 constant AUTO_CONVERT_AUTOMATIC_SCAN_STEPS = 8;
// Default economic policy values. Authoritative runtime limits live in the policy namespace.
uint256 constant AUTO_CONVERT_DEFAULT_MIN_WELL_FEE_BPS = 25;
uint256 constant AUTO_CONVERT_DEFAULT_MAX_HOURLY_PRICE_STEP_BPS = 25;
