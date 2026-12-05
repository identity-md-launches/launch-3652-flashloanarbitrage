// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {ArbitrageHandler} from "./ArbitrageHandler.sol";

contract FlashLoanArbitrageInvariantTest is Test {
    ArbitrageHandler internal handler;

    function setUp() public {
        handler = new ArbitrageHandler();
        bytes4[] memory selectors = new bytes4[](16);
        selectors[0] = handler.trade.selector;
        selectors[1] = handler.donate.selector;
        selectors[2] = handler.recover.selector;
        selectors[3] = handler.pause.selector;
        selectors[4] = handler.configureUser.selector;
        selectors[5] = handler.invalidate.selector;
        selectors[6] = handler.proposeOwner.selector;
        selectors[7] = handler.acceptOwner.selector;
        selectors[8] = handler.changeOperator.selector;
        selectors[9] = handler.changeVenue.selector;
        selectors[10] = handler.unauthorizedAdministration.selector;
        selectors[11] = handler.staleTrade.selector;
        selectors[12] = handler.unsolicitedCallback.selector;
        selectors[13] = handler.rejectedTrade.selector;
        selectors[14] = handler.reentrantTrade.selector;
        selectors[15] = handler.lockedLenderChange.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector(address(handler), selectors));
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 64
    function invariant_ValueAuthorizationAndStateMatchIndependentModel() public view {
        handler.assertModel();
    }

    /// @dev Deterministic coverage proves the handler can execute every provider, deep failure,
    /// donation/recovery, revocation, replay and ownership change, rather than only generate reverts.
    function test_HandlerExercisesRealTradesAndFailurePaths() public {
        for (uint256 i; i < 3; ++i) {
            handler.trade(i << 2, 1e12, 101, 3);
            handler.assertModel();
        }
        for (uint256 i; i < 12; ++i) {
            handler.rejectedTrade(i << 4, 1e12);
            handler.assertModel();
        }
        for (uint256 i; i < 4; ++i) {
            handler.donate(i, 1000);
        }
        handler.pause(true);
        for (uint256 i; i < 4; ++i) {
            handler.recover(4 + i, 1000);
        }
        handler.proposeOwner(1);
        handler.acceptOwner(1);
        handler.changeOperator(0);
        handler.changeVenue(0, false);
        handler.configureUser(0, false);
        handler.trade(0, 1e12, 100, 1);
        handler.pause(false);
        handler.trade(0, 1e12, 100, 1);
        handler.reentrantTrade(0, 1e12);
        handler.staleTrade(0);
        handler.invalidate(1);
        handler.unsolicitedCallback(0, bytes32(0));
        handler.unauthorizedAdministration(0);
        for (uint256 i; i < 12; ++i) {
            handler.lockedLenderChange(i);
        }
        handler.pause(true);
        for (uint256 i; i < 12; ++i) {
            handler.lockedLenderChange(i);
        }
        handler.assertModel();
        assertEq(handler.successfulTrades(), 4);
        assertGe(handler.rejectedTrades(), 15);
        assertEq(handler.donations(), 4);
        assertEq(handler.successfulRecoveries(), 4);
    }
}
