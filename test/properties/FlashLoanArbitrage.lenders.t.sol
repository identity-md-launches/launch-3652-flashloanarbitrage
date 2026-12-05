// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {FlashLoanArbitrage as Arb} from "src/FlashLoanArbitrage.sol";
import {MockLender} from "../mocks/MockLender.sol";

/// @dev Lender installation: slots are correctable (replace or clear) only until the first unpause,
/// and write-once afterwards. Random owner/outsider/pause sequences are checked against a model
/// that states the brief's rules rather than mirroring the implementation's branch order.
contract FlashLoanArbitrageLenderSlotsTest is Test {
    Arb internal arb;
    address internal owner = makeAddr("lender-owner");
    address internal outsider = makeAddr("lender-outsider");
    address internal eoa = makeAddr("lender-eoa");
    address[4] internal live;

    address[3] internal model;
    bool internal modelPaused = true;
    bool internal modelLocked;

    function setUp() public {
        arb = new Arb(owner);
        for (uint256 i; i < 4; ++i) {
            live[i] = address(new MockLender());
        }
    }

    function _target(uint256 choice) internal view returns (address) {
        choice %= 7;
        if (choice < 4) return live[choice];
        if (choice == 4) return address(0);
        if (choice == 5) return eoa;
        return address(arb);
    }

    function _usedElsewhere(address target) internal view returns (bool) {
        for (uint256 i; i < 3; ++i) {
            if (model[i] == target) return true;
        }
        return false;
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_LenderSlotsCorrectableUntilFirstUnpauseThenPermanent(uint256 seed) public {
        for (uint256 step; step < 16; ++step) {
            uint256 r = uint256(keccak256(abi.encode(seed, step)));
            uint256 op = r % 8;
            if (op == 0) {
                vm.prank(owner);
                arb.setPaused(r >> 8 & 1 == 0);
                modelPaused = r >> 8 & 1 == 0;
                if (!modelPaused) modelLocked = true;
            } else if (op == 1) {
                vm.prank(outsider);
                vm.expectRevert(Arb.Unauthorized.selector);
                arb.configureLender(Arb.Lender(r >> 8 & 1 == 0 ? 0 : 2), _target(r >> 16));
            } else {
                uint256 slot = (r >> 8) % 3;
                address target = _target(r >> 16);
                bytes4 expected;
                bool hasCode = target.code.length != 0 && target != address(arb);
                if (!modelPaused) {
                    expected = Arb.InvalidConfiguration.selector;
                } else if (modelLocked) {
                    // After the first unpause: a filled slot never changes; an empty one takes a
                    // distinct live contract once.
                    if (model[slot] != address(0)) expected = Arb.AlreadyConfigured.selector;
                    else if (!hasCode || _usedElsewhere(target)) expected = Arb.InvalidConfiguration.selector;
                } else if (target != address(0) && (!hasCode || _usedElsewhere(target))) {
                    expected = Arb.InvalidConfiguration.selector;
                }
                vm.prank(owner);
                if (expected != bytes4(0)) vm.expectRevert(expected);
                arb.configureLender(Arb.Lender(slot), target);
                if (expected == bytes4(0)) model[slot] = target;
            }
            _assertModel();
        }
    }

    function _assertModel() internal view {
        assertEq(arb.paused(), modelPaused);
        assertEq(arb.lendersLocked(), modelLocked, "lock state");
        for (uint256 i; i < 3; ++i) {
            address actual = arb.lenders(Arb.Lender(i));
            assertEq(actual, model[i], "slot differs from model");
            if (actual != address(0)) {
                assertGt(actual.code.length, 0, "slot without code");
                assertTrue(actual != address(arb), "self as lender");
                for (uint256 j = i + 1; j < 3; ++j) {
                    assertTrue(arb.lenders(Arb.Lender(j)) != actual, "duplicate lender");
                }
            }
        }
    }

    /// @dev A mis-pasted address is correctable before launch, then frozen by the first unpause even
    /// if the owner pauses again.
    function test_CorrectionWindowClosesAtFirstUnpause() public {
        vm.startPrank(owner);
        arb.configureLender(Arb.Lender.Morpho, live[0]);
        arb.configureLender(Arb.Lender.Morpho, live[1]);
        arb.configureLender(Arb.Lender.Morpho, address(0));
        arb.configureLender(Arb.Lender.Morpho, live[2]);
        arb.configureLender(Arb.Lender.Balancer, live[0]);
        assertFalse(arb.lendersLocked());
        arb.setPaused(false);
        assertTrue(arb.lendersLocked());
        vm.expectRevert(Arb.InvalidConfiguration.selector);
        arb.configureLender(Arb.Lender.Aave, live[3]);
        arb.setPaused(true);
        assertTrue(arb.lendersLocked(), "pausing must not reopen the window");
        vm.expectRevert(Arb.AlreadyConfigured.selector);
        arb.configureLender(Arb.Lender.Morpho, address(0));
        vm.expectRevert(Arb.AlreadyConfigured.selector);
        arb.configureLender(Arb.Lender.Balancer, live[3]);
        vm.expectRevert(Arb.InvalidConfiguration.selector);
        arb.configureLender(Arb.Lender.Aave, address(0));
        vm.expectRevert(Arb.InvalidConfiguration.selector);
        arb.configureLender(Arb.Lender.Aave, live[2]);
        arb.configureLender(Arb.Lender.Aave, live[3]);
        vm.expectRevert(Arb.AlreadyConfigured.selector);
        arb.configureLender(Arb.Lender.Aave, live[1]);
        vm.stopPrank();
        assertEq(arb.lenders(Arb.Lender.Morpho), live[2]);
        assertEq(arb.lenders(Arb.Lender.Balancer), live[0]);
        assertEq(arb.lenders(Arb.Lender.Aave), live[3]);
    }
}
