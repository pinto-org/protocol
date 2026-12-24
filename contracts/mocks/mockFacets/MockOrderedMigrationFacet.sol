// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {AppStorage} from "contracts/beanstalk/storage/AppStorage.sol";
import {GerminationSide} from "contracts/beanstalk/storage/System.sol";
import {LibTokenSilo} from "contracts/libraries/Silo/LibTokenSilo.sol";

/// @dev LOCAL TEST FIXTURE ONLY. Never included in the production facet inventory.
contract MockOrderedMigrationFacet {
    AppStorage internal s;

    function seedMigrationCrate(
        address account,
        address token,
        int96 stem,
        uint128 amount,
        uint128 bdv
    ) external {
        s.sys.bean = address(100);
        s.sys.silo.assetSettings[token].selector = bytes4(uint32(1));
        LibTokenSilo.addDepositToAccount(
            account,
            token,
            stem,
            amount,
            bdv,
            LibTokenSilo.Transfer.noEmitTransferSingle
        );
        s.sys.silo.balances[token].deposited += amount;
        s.sys.silo.balances[token].depositedBdv += bdv;
    }

    function removeMigrationCrate(
        address account,
        address token,
        int96 stem,
        uint128 amount
    ) external {
        uint256 bdv = LibTokenSilo.removeDepositFromAccount(account, token, stem, amount);
        s.sys.silo.balances[token].deposited -= amount;
        s.sys.silo.balances[token].depositedBdv -= uint128(bdv);
    }

    function germinateMigrationAmount(address token, uint128 amount, uint128 bdv) external {
        s.sys.silo.balances[token].deposited -= amount;
        s.sys.silo.balances[token].depositedBdv -= bdv;
        s.sys.silo.germinating[GerminationSide.ODD][token].amount += amount;
        s.sys.silo.germinating[GerminationSide.ODD][token].bdv += bdv;
    }

    function earnMigrationPinto(uint128 amount) external {
        s.sys.silo.balances[address(100)].deposited += amount;
        s.sys.silo.balances[address(100)].depositedBdv += amount;
        s.sys.silo.earnedBeans += amount;
    }
}
