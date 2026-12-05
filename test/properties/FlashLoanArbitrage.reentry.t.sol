// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ArbitragePropertyFixture, Arb} from "../helpers/ArbitragePropertyFixture.sol";

/// @dev Records the exact rejection and phase. A failed attempted call is not swallowed by the test.
contract MutationProbe {
    Arb internal immutable arb;
    bytes internal payload;
    uint256 public phaseMask;
    uint256 public attempts;
    bool public unexpectedResult;

    constructor(Arb target) {
        arb = target;
    }

    function configure(bytes memory call_) external {
        payload = call_;
        phaseMask = 0;
        attempts = 0;
        unexpectedResult = false;
    }

    function probe() external {
        phaseMask |= 1 << uint256(arb.phase());
        ++attempts;
        (bool ok, bytes memory result) = address(arb).call(payload);
        if (ok || keccak256(result) != keccak256(abi.encodeWithSelector(Arb.Busy.selector))) {
            unexpectedResult = true;
        }
    }
}

/// forge-config: default.fuzz.runs = 1000
contract FlashLoanArbitrageReentryTest is ArbitragePropertyFixture {
    MutationProbe internal probe;

    function setUp() public {
        _deployFixture();
        probe = new MutationProbe(arb);
        // Owner-only mutators must fail because of the lock, not simply because a router is not owner.
        vm.prank(owners[0]);
        arb.transferOwnership(address(probe));
        vm.startPrank(address(probe));
        arb.acceptOwnership();
        arb.transferOwnership(address(probe));
        vm.stopPrank();
    }

    function testFuzz_AllMutatorsStayLockedThroughSwapsRepaymentAndPayout(uint32 seed, bool tokenCallback)
        public
    {
        uint256 kind = seed % 3;
        Arb.Trade memory t = _makeTrade(0, 1e12, 7, kind, 4, seed >> 8);
        _price(t, t.amount + 107);
        probe.configure(_mutation((seed >> 2) % 13, t));
        if (tokenCallback) tokens[0].setReentry(address(probe), abi.encodeCall(probe.probe, ()));
        else router.setReentry(address(probe), abi.encodeCall(probe.probe, ()));
        assertEq(_executeAs(keepers[0], t), 90);
        assertGt(probe.attempts(), 0, "callback was never reached");
        assertFalse(probe.unexpectedResult(), "mutator did not reject with Busy");
        uint256 mask = 1 << uint256(Arb.Phase.Swapping);
        if (tokenCallback) {
            mask |= (1 << uint256(Arb.Phase.AwaitingLoan)) | (1 << uint256(Arb.Phase.Paying));
            if (kind != 1) mask |= 1 << uint256(Arb.Phase.AwaitingRepayment);
        }
        assertEq(probe.phaseMask(), mask, "missing external-call phase coverage");
        assertEq(arb.nonces(address(probe)), 0);
        assertEq(arb.nonces(users[0]), t.nonce + 1);
        assertEq(arb.owner(), address(probe));
        assertEq(arb.pendingOwner(), address(probe));
        assertEq(arb.operator(), operator);
        assertFalse(arb.paused());
        assertFalse(arb.routeTokens(address(probe), address(tokens[1])));
        assertEq(tokens[0].balanceOf(users[0]), WALLET_BALANCE + 90);
        assertEq(tokens[0].balanceOf(keepers[0]), 7);
        assertEq(tokens[0].balanceOf(operator), 10);
        _assertNoApprovalsOrLock();
    }

    function testFuzz_RecoveryKeepsOwnerMutatorsLocked(uint8 mutation, uint96 rawAmount) public {
        uint256 amount = bound(rawAmount, 1, 1e24);
        Arb.Trade memory t = _makeTrade(0, 1e12, 0, 0, 2, 2);
        probe.configure(_mutation(mutation % 13, t));
        tokens[0].setReentry(address(probe), abi.encodeCall(probe.probe, ()));
        tokens[0].mint(address(arb), amount);
        vm.startPrank(address(probe));
        arb.setPaused(true);
        arb.recoverToken(address(tokens[0]), amount);
        vm.stopPrank();
        assertEq(probe.attempts(), 1);
        assertEq(probe.phaseMask(), 1 << uint256(Arb.Phase.Paying));
        assertFalse(probe.unexpectedResult());
        assertEq(tokens[0].balanceOf(address(probe)), amount);
        assertEq(tokens[0].balanceOf(address(arb)), 0);
        assertEq(arb.nonces(address(probe)), 0);
        assertEq(arb.owner(), address(probe));
        assertEq(arb.pendingOwner(), address(probe));
        _assertNoApprovalsOrLock();
    }

    function _mutation(uint256 which, Arb.Trade memory t) private view returns (bytes memory) {
        if (which == 0) return abi.encodeCall(arb.transferOwnership, (outsider));
        if (which == 1) return abi.encodeCall(arb.acceptOwnership, ());
        if (which == 2) return abi.encodeCall(arb.setOperator, (outsider));
        if (which == 3) return abi.encodeCall(arb.setPaused, (true));
        if (which == 4) return abi.encodeCall(arb.configureLender, (Arb.Lender.Morpho, address(router)));
        if (which == 5) return abi.encodeCall(arb.setVenue, (Arb.Venue.V2, address(router), false));
        if (which == 6) return abi.encodeCall(arb.setHook, (address(router), true));
        if (which == 7) return abi.encodeCall(arb.setRules, (address(tokens[0]), _defaultRules(keepers[0])));
        if (which == 8) return abi.encodeCall(arb.revokeRules, (address(tokens[0])));
        if (which == 9) return abi.encodeCall(arb.setRouteToken, (address(tokens[1]), true));
        if (which == 10) return abi.encodeCall(arb.invalidateNonce, ());
        if (which == 11) return abi.encodeCall(arb.recoverToken, (address(tokens[0]), 1));
        return abi.encodeCall(arb.executeArbitrage, (t));
    }
}
