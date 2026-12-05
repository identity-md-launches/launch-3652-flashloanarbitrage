// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ArbitragePropertyFixture, Arb, IV4Manager} from "../helpers/ArbitragePropertyFixture.sol";
import {TokenOps} from "src/libraries/TokenOps.sol";

/// forge-config: default.fuzz.runs = 1000
contract FlashLoanArbitrageFuzzTest is ArbitragePropertyFixture {
    function setUp() public {
        _deployFixture();
    }

    event ArbitrageExecuted(
        address indexed user,
        address indexed token,
        Arb.Lender indexed lender,
        uint256 nonce,
        uint256 amount,
        uint256 loanFee,
        uint256 grossProfit,
        uint256 cost,
        uint256 operatorProfit,
        uint256 userProfit
    );

    function testFuzz_MixedRoutesConserveValueAndEmitActualPayouts(
        uint128 rawAmount,
        uint96 rawNet,
        uint96 rawCost,
        uint64 rawFee,
        uint96 dust,
        uint32 seed
    ) public {
        uint256 amount = bound(rawAmount, 1, 1e24);
        uint256 cost = bound(rawCost, 0, 1e20);
        uint256 net = bound(rawNet, _minNet(cost), 1e24);
        uint256 kind = seed % 3;
        uint256 fee = kind == 0 ? 0 : uint256(rawFee);
        uint256 who = (seed >> 2) % 2;
        address sender = (seed >> 3) % 2 == 0 ? users[who] : keepers[who];
        // The operator, user and gas payer may be the same account. Credit each payment once.
        address payee = (seed >> 4) % 3 == 0 ? users[who] : ((seed >> 4) % 3 == 1 ? sender : operator);
        vm.startPrank(owners[0]);
        arb.setPaused(true);
        arb.setOperator(payee);
        arb.setPaused(false);
        vm.stopPrank();
        providers[kind].configure(fee, 0);
        Arb.Trade memory t = _makeTrade(who, amount, cost, kind, 2 + (seed >> 6) % 3, seed >> 8);
        t.maxLoanFee = fee;
        uint256 output = amount + fee + cost + net;
        _price(t, output);
        uint256[4] memory supplies;
        for (uint256 i; i < 4; ++i) {
            tokens[i].mint(address(arb), uint256(dust) + i);
            supplies[i] = tokens[i].totalSupply();
        }
        uint256 beforeLender = tokens[0].balanceOf(address(providers[kind]));
        uint256 beforeVenues = tokens[0].balanceOf(address(router)) + tokens[0].balanceOf(address(manager));
        address[14] memory accounts = _accounts();
        uint256[14] memory beforeWallets;
        for (uint256 i = 6; i < accounts.length; ++i) {
            beforeWallets[i] = tokens[0].balanceOf(accounts[i]);
        }
        (uint256 operatorShare, uint256 userProfit) = _split(cost + net, cost);
        assertGt(userProfit, 0);
        assertEq(operatorShare + userProfit + cost, cost + net, "split must exhaust gross profit");
        vm.expectEmit(true, true, true, true, address(arb));
        emit ArbitrageExecuted(
            t.user, t.loanToken, t.lender, t.nonce, amount, fee, cost + net, cost, operatorShare, userProfit
        );
        assertEq(_executeAs(sender, t), userProfit);
        for (uint256 i = 6; i < accounts.length; ++i) {
            uint256 credit = (accounts[i] == sender ? cost : 0) + (accounts[i] == payee ? operatorShare : 0)
                + (accounts[i] == t.user ? userProfit : 0);
            assertEq(tokens[0].balanceOf(accounts[i]), beforeWallets[i] + credit, "wrong beneficiary");
        }
        assertEq(tokens[0].balanceOf(address(providers[kind])), beforeLender + fee);
        assertEq(
            tokens[0].balanceOf(address(router)) + tokens[0].balanceOf(address(manager)),
            beforeVenues - fee - cost - net,
            "profit must come from swaps"
        );
        for (uint256 i; i < 4; ++i) {
            assertEq(tokens[i].balanceOf(address(arb)), uint256(dust) + i, "spent an idle balance");
            assertEq(tokens[i].totalSupply(), supplies[i], "changed supply");
            if (i != 0) {
                assertEq(tokens[i].balanceOf(users[0]), WALLET_BALANCE, "pulled user funds");
                assertEq(tokens[i].balanceOf(users[1]), WALLET_BALANCE, "pulled other user's funds");
                assertEq(
                    tokens[i].balanceOf(address(router)) + tokens[i].balanceOf(address(manager)),
                    2 * LIQUIDITY,
                    "intermediate units not conserved"
                );
            }
        }
        assertEq(arb.nonces(t.user), t.nonce + 1);
        assertEq(arb.nonces(users[1 - who]), 4, "consumed another user's nonce");
        _assertNoApprovalsOrLock();
    }

    function testFuzz_MinimumIsAfterCostAndFee_ExactBoundary(
        uint96 rawNet,
        uint64 cost,
        uint64 fee,
        uint32 seed,
        bool ruleSetsMinimum
    ) public {
        uint256 net = bound(rawNet, _minNet(cost), 1e24 + uint256(cost));
        uint256 kind = 1 + seed % 2;
        (, uint256 userProfit) = _split(uint256(cost) + net, cost);
        Arb.Rules memory r = _defaultRules(keepers[0]);
        if (ruleSetsMinimum) r.minNetProfit = userProfit + 1;
        vm.prank(users[0]);
        arb.setRules(address(tokens[0]), r);
        Arb.Trade memory t = _makeTrade(0, 1e6, cost, kind, 2 + (seed >> 2) % 3, seed >> 4);
        if (!ruleSetsMinimum) t.minNetProfit = userProfit + 1;
        t.maxLoanFee = fee;
        providers[kind].configure(fee, 0);
        _price(t, t.amount + fee + cost + net);
        _revertsAtomically(
            t, abi.encodeWithSelector(Arb.InsufficientProfit.selector, userProfit, userProfit + 1)
        );
        if (ruleSetsMinimum) {
            r.minNetProfit = userProfit;
            vm.prank(users[0]);
            arb.setRules(address(tokens[0]), r);
            t.nonce = arb.nonces(users[0]);
        } else {
            t.minNetProfit = userProfit;
        }
        assertEq(_executeAs(keepers[0], t), userProfit);
        _assertNoApprovalsOrLock();
    }

    function testFuzz_OneUnitOverFeeCapRollsBack_ExactCapPays(uint64 rawFee, uint96 rawNet, uint32 seed)
        public
    {
        uint256 fee = bound(rawFee, 1, type(uint64).max);
        uint256 net = bound(rawNet, 1, 1e24);
        uint256 kind = 1 + seed % 2;
        providers[kind].configure(fee, 0);
        Arb.Trade memory t = _makeTrade(0, 1e12, 0, kind, 2 + (seed >> 2) % 3, seed >> 4);
        t.maxLoanFee = fee - 1;
        _price(t, t.amount + fee + net);
        _revertsAtomically(t, abi.encodeWithSelector(Arb.FeeTooHigh.selector));
        t.maxLoanFee = fee;
        assertEq(_executeAs(keepers[0], t), net - net / 10);
        assertEq(tokens[0].balanceOf(address(providers[kind])), LIQUIDITY + fee);
        _assertNoApprovalsOrLock();
    }

    /// @dev The declared cost is paid from the user's 90% only: a cost equal to (or above) that
    /// share rejects, the largest accepted cost leaves the user exactly one unit, and in every case
    /// the operator still receives 10% of gross profit.
    function testFuzz_CostCannotConsumeUserShareOrOperatorShare(uint96 rawGross, uint32 seed, uint8 excess)
        public
    {
        uint256 gross = bound(rawGross, 1, 1e24);
        (uint256 operatorShare, uint256 userShare) = _split(gross, 0);
        uint256 over = excess % 3 == 0 ? 0 : excess % 3 == 1 ? operatorShare : operatorShare + 1 + excess;
        Arb.Trade memory t = _makeTrade(0, 1e12, userShare + over, seed % 3, 2, seed >> 2);
        _price(t, t.amount + gross);
        _revertsAtomically(t, abi.encodeWithSelector(Arb.InsufficientProfit.selector, 0, 1));
        t.cost = userShare - 1;
        uint256 beforeOperator = tokens[0].balanceOf(operator);
        assertEq(_executeAs(keepers[0], t), 1, "last unit belongs to user");
        assertEq(tokens[0].balanceOf(operator) - beforeOperator, operatorShare, "cost reduced operator share");
        assertEq(tokens[0].balanceOf(keepers[0]), userShare - 1, "keeper reimbursed beyond user share");
        _assertNoApprovalsOrLock();
    }

    /// @dev The operator share depends on gross profit alone, whatever cost a caller declares.
    function testFuzz_OperatorShareIndependentOfDeclaredCost(uint96 rawGross, uint96 rawCost, uint32 seed)
        public
    {
        uint256 gross = bound(rawGross, 2, 1e24);
        (uint256 operatorShare, uint256 userShare) = _split(gross, 0);
        uint256 cost = bound(rawCost, 0, userShare - 1);
        Arb.Trade memory t = _makeTrade(0, 1e12, cost, seed % 3, 2 + (seed >> 2) % 3, seed >> 4);
        _price(t, t.amount + gross);
        address sender = (seed >> 1) % 2 == 0 ? users[0] : keepers[0];
        uint256 beforeOperator = tokens[0].balanceOf(operator);
        uint256 beforeUser = tokens[0].balanceOf(users[0]);
        uint256 beforeSender = tokens[0].balanceOf(sender);
        assertEq(_executeAs(sender, t), userShare - cost);
        assertEq(tokens[0].balanceOf(operator) - beforeOperator, operatorShare);
        if (sender == users[0]) {
            assertEq(tokens[0].balanceOf(users[0]) - beforeUser, userShare, "self-execution keeps 90%");
        } else {
            assertEq(tokens[0].balanceOf(users[0]) - beforeUser, userShare - cost);
            assertEq(tokens[0].balanceOf(sender) - beforeSender, cost);
        }
        _assertNoApprovalsOrLock();
    }

    function testFuzz_LossCannotSpendDonationsOrUserBalances(
        uint96 rawAmount,
        uint96 rawLoss,
        uint96 donation,
        uint64 rawFee,
        uint32 seed
    ) public {
        uint256 amount = bound(rawAmount, 2, 1e24);
        uint256 kind = seed % 3;
        uint256 fee = kind == 0 ? 0 : rawFee;
        uint256 output = amount + fee - bound(rawLoss, 0, amount + fee - 1);
        Arb.Trade memory t = _makeTrade(0, amount, 0, kind, 2 + (seed >> 2) % 3, seed >> 4);
        t.maxLoanFee = fee;
        providers[kind].configure(fee, 0);
        for (uint256 i; i < 4; ++i) {
            tokens[i].mint(address(arb), uint256(donation) + i);
        }
        _price(t, output);
        _revertsAtomically(t, abi.encodeWithSelector(Arb.InsufficientProfit.selector, 0, 1));
        vm.startPrank(owners[0]);
        arb.setPaused(true);
        for (uint256 i; i < 4; ++i) {
            arb.recoverToken(address(tokens[i]), uint256(donation) + i);
        }
        vm.stopPrank();
        for (uint256 i; i < 4; ++i) {
            assertEq(tokens[i].balanceOf(address(arb)), 0);
            assertEq(tokens[i].balanceOf(owners[0]), uint256(donation) + i);
        }
    }

    function testFuzz_LenderFaultsRollbackEvenAfterCallback(uint96 rawAmount, uint32 seed) public {
        uint256 kind = seed % 3;
        uint256 mode;
        if (kind == 0) {
            uint256[6] memory modes = [uint256(1), 2, 3, 4, 5, 8];
            mode = modes[(seed >> 2) % 6];
        } else if (kind == 1) {
            uint256[8] memory modes = [uint256(1), 3, 4, 5, 6, 8, 10, 11];
            mode = modes[(seed >> 2) % 8];
        } else {
            uint256[8] memory modes = [uint256(1), 2, 3, 4, 5, 6, 7, 8];
            mode = modes[(seed >> 2) % 8];
        }
        Arb.Trade memory t = _makeTrade(0, bound(rawAmount, 1, 1e24), 1, kind, 4, seed >> 6);
        _price(t, t.amount + 101);
        providers[kind].configure(0, mode);
        bytes4 error_ = mode == 8
            ? Arb.LoanNotReceived.selector
            : mode == 2 ? Arb.LoanNotRepaid.selector : Arb.InvalidCallback.selector;
        _revertsAtomically(t, abi.encodeWithSelector(error_));
        providers[kind].configure(0, 0);
        assertEq(_executeAs(keepers[0], t), 90, "failed callback poisoned retry");
        _assertNoApprovalsOrLock();
    }

    function testFuzz_InvalidRoutesAreAtomic(uint32 seed) public {
        Arb.Trade memory t = _makeTrade(0, 1e6, 0, seed % 3, 4, seed >> 8);
        _price(t, t.amount + 100);
        uint256 mutation = (seed >> 2) % 12;
        uint256 leg = (seed >> 6) % 4;
        if (mutation < 3) {
            t.legs = new Arb.Leg[](mutation == 0 ? 0 : mutation == 1 ? 1 : 5);
        } else if (mutation == 3) {
            t.legs[leg].tokenOut = t.legs[leg].tokenIn;
        } else if (mutation == 4) {
            t.legs[leg].minAmountOut = 0;
        } else if (mutation == 5) {
            t.legs[leg].tokenIn = outsider;
        } else if (mutation == 6) {
            t.legs[3].tokenOut = address(tokens[1]);
        } else if (mutation == 7) {
            t.legs[2].tokenOut = address(tokens[1]);
            t.legs[3].tokenIn = address(tokens[1]);
        } else if (mutation == 8) {
            t.legs[1].tokenOut = address(tokens[0]);
            t.legs[2].tokenIn = address(tokens[0]);
        } else if (mutation == 9) {
            t.legs[leg].target = outsider;
        } else if (mutation == 10) {
            vm.prank(users[0]);
            arb.setRouteToken(address(tokens[1 + leg % 3]), false);
            t.nonce = arb.nonces(users[0]);
        } else {
            // A router allowed for V2/V3 is not thereby allowed as a V4 manager.
            t.legs[leg].venue = Arb.Venue.V4;
            t.legs[leg].target = address(router);
        }
        _revertsAtomically(t, abi.encodeWithSelector(Arb.InvalidRoute.selector));
    }

    function testFuzz_SizeCostGasAndExpiryBoundaries(uint128 rawLimit, uint32 seed) public {
        vm.warp(1000);
        vm.roll(100);
        uint256 limit = bound(rawLimit, 1, 1e24);
        Arb.Rules memory r = _defaultRules(keepers[0]);
        r.maxAmount = limit;
        r.maxCost = limit;
        vm.prank(users[0]);
        arb.setRules(address(tokens[0]), r);
        Arb.Trade memory t = _makeTrade(0, limit, limit, seed % 3, 2, seed >> 6);
        _price(t, 11 * limit + 1000);
        uint256 mutation = (seed >> 2) % 7;
        bytes4 error_ = Arb.InvalidTrade.selector;
        if (mutation == 0) t.amount = 0;
        if (mutation == 1) t.amount = limit + 1;
        if (mutation == 2) t.cost = limit + 1;
        if (mutation == 3) vm.txGasPrice(r.maxGasPrice + 1);
        if (mutation == 4) {
            t.deadline = block.timestamp - 1;
            error_ = Arb.Expired.selector;
        }
        if (mutation == 5) {
            t.validUntilBlock = block.number - 1;
            error_ = Arb.Expired.selector;
        }
        if (mutation == 6) t.validUntilBlock = block.number + 6;
        _revertsAtomically(t, abi.encodeWithSelector(error_));
        t.amount = limit;
        t.cost = limit;
        t.deadline = block.timestamp;
        t.validUntilBlock = block.number + 5;
        vm.txGasPrice(r.maxGasPrice);
        (, uint256 userProfit) = _split(10 * limit + 1000, limit);
        assertEq(_executeAs(keepers[0], t), userProfit);
    }

    function testFuzz_Uint256LoanAmountsAboveUserCapFailClosed(uint256 rawAmount) public {
        Arb.Trade memory t = _makeTrade(0, 1, 0, 0, 2, 2);
        t.amount = bound(rawAmount, uint256(type(uint128).max) + 1, type(uint256).max);
        _revertsAtomically(t, abi.encodeWithSelector(Arb.InvalidTrade.selector));
    }

    function testFuzz_V4MalformedPoolAndSignedAmountBounds(uint32 seed) public {
        Arb.Trade memory t = _makeTrade(0, 1e6, 0, seed % 3, 2, 0);
        uint256 mutation = (seed >> 2) % 6;
        (IV4Manager.PoolKey memory key,) = abi.decode(t.legs[0].data, (IV4Manager.PoolKey, bytes));
        if (mutation == 0) key.currency0 = address(0);
        if (mutation == 1) (key.currency0, key.currency1) = (key.currency1, key.currency0);
        if (mutation == 2) key.tickSpacing = (seed >> 8) % 2 == 0 ? int24(0) : int24(-1);
        if (mutation == 3) key.hooks = address(router);
        if (mutation == 4) {
            address x = address(tokens[2]);
            address y = address(tokens[3]);
            (key.currency0, key.currency1) = x < y ? (x, y) : (y, x);
        }
        if (mutation == 5) t.amount = uint256(uint128(type(int128).max)) + 1;
        t.legs[0].data = abi.encode(key, bytes("untrusted-hook-data"));
        _price(t, t.amount + 100);
        _revertsAtomically(t, abi.encodeWithSelector(Arb.InvalidRoute.selector));
    }

    function testFuzz_V4CallbackAndSettlementFaultsAreAtomic(uint96 rawAmount, uint32 seed) public {
        uint256 amount = bound(rawAmount, 2, 1e24);
        uint256 mode = 1 + (seed >> 2) % 5;
        Arb.Trade memory t = _makeTrade(0, amount, 0, seed % 3, 2, 0);
        _price(t, amount + 100);
        manager.configure(1, 1, mode);
        _revertsAtomically(
            t, abi.encodeWithSelector(mode < 4 ? Arb.InvalidCallback.selector : Arb.PartialSwap.selector)
        );
        manager.configure(1, 1, 0);
        assertEq(_executeAs(keepers[0], t), 90);
        _assertNoApprovalsOrLock();
    }

    function test_V4LargestSignedAmountsBothDirections() public {
        uint256 maximum = uint256(uint128(type(int128).max));
        for (uint256 position; position < 2; ++position) {
            Arb.Trade memory t = _makeTrade(0, maximum - 100, 0, position + 1, 2, position);
            _price(t, maximum);
            assertEq(_executeAs(keepers[0], t), 90);
            _assertNoApprovalsOrLock();
        }
    }

    function testFuzz_BlockedPayoutRecipientRollsBackAndCanRetry(uint96 rawNet, uint32 seed) public {
        uint256 net = bound(rawNet, 10, 1e24);
        uint256 recipient = (seed >> 2) % 3;
        tokens[0].setBlockedRecipient(recipient == 0 ? keepers[0] : recipient == 1 ? operator : users[0]);
        Arb.Trade memory t = _makeTrade(0, 1e12, 7, seed % 3, 4, seed >> 4);
        _price(t, t.amount + 7 + net);
        _revertsAtomically(t, abi.encodeWithSelector(TokenOps.TokenCallFailed.selector, address(tokens[0])));
        tokens[0].setBlockedRecipient(address(0));
        (, uint256 userProfit) = _split(7 + net, 7);
        assertEq(_executeAs(keepers[0], t), userProfit);
        _assertNoApprovalsOrLock();
    }

    function testFuzz_OptionalReturnAndResetFirstTokensRepeatSafely(uint96 rawNet, uint32 seed) public {
        uint256 net = bound(rawNet, 1, 1e24);
        for (uint256 i; i < 4; ++i) {
            tokens[i].setBehavior(false, true, true, false);
        }
        for (uint256 repeat; repeat < 2; ++repeat) {
            Arb.Trade memory t = _makeTrade(0, 1e12, 0, (seed + uint256(repeat)) % 3, 4, seed >> 2);
            _price(t, t.amount + net);
            assertEq(_executeAs(keepers[0], t), net - net / 10);
            _assertNoApprovalsOrLock();
        }
        assertEq(tokens[0].balanceOf(users[0]), WALLET_BALANCE + 2 * (net - net / 10));
    }

    function testFuzz_FalseReturningTokenAtEveryLegFailsAtomically(uint32 seed) public {
        uint256 tokenIndex = (seed >> 2) % 4;
        tokens[tokenIndex].setBehavior(true, false, false, false);
        Arb.Trade memory t = _makeTrade(0, 1e12, 0, seed % 3, 4, seed >> 4);
        _price(t, t.amount + 100);
        _revertsAtomically(
            t, abi.encodeWithSelector(TokenOps.TokenCallFailed.selector, address(tokens[tokenIndex]))
        );
    }

    function testFuzz_DirectCallbacksRejectEvenTrustedSender(uint96 amount, bytes32 data, uint8 caller)
        public
    {
        bytes32 beforeState = _accountingDigest();
        for (uint256 kind; kind < 4; ++kind) {
            address sender =
                caller % 2 == 0 ? outsider : kind == 3 ? address(manager) : address(providers[kind]);
            vm.prank(sender);
            vm.expectRevert(Arb.InvalidCallback.selector);
            if (kind == 0) arb.onMorphoFlashLoan(amount, abi.encode(data));
            if (kind == 1) {
                arb.receiveFlashLoan(new address[](0), new uint256[](0), new uint256[](0), abi.encode(data));
            }
            if (kind == 2) {
                arb.executeOperation(address(tokens[0]), amount, 0, address(arb), abi.encode(data));
            }
            if (kind == 3) arb.unlockCallback(abi.encode(data));
        }
        assertEq(_accountingDigest(), beforeState);
    }

    function testFuzz_RulesAreTokenSpecificAndNonceInvalidationIsGlobal(uint32 seed, uint96 rawAmount)
        public
    {
        uint256 index = 1 + (seed >> 2) % 3;
        uint256 kind = seed % 3;
        uint256 amount = bound(rawAmount, 1, 1e24);
        Arb.Trade memory oldLoanAssetTrade = _makeTrade(0, amount, 0, kind, 2, 2);
        Arb.Trade memory t = _makeTrade(0, amount, 0, kind, 2, 2);
        t.loanToken = address(tokens[index]);
        t.legs[0].tokenIn = t.loanToken;
        t.legs[0].tokenOut = address(tokens[0]);
        t.legs[1].tokenIn = address(tokens[0]);
        t.legs[1].tokenOut = t.loanToken;
        tokens[index].mint(address(providers[kind]), LIQUIDITY);
        _price(t, amount + 100);
        _revertsAtomically(t, abi.encodeWithSelector(Arb.Unauthorized.selector));

        // A separate token has separate rules and may have a different executor.
        vm.prank(users[0]);
        arb.setRules(t.loanToken, _defaultRules(keepers[1]));
        t.nonce = arb.nonces(users[0]);
        _revertsAtomicallyAs(keepers[1], t, abi.encodeWithSelector(Arb.InvalidRoute.selector));
        vm.prank(users[0]);
        arb.setRouteToken(address(tokens[0]), true);
        t.nonce = arb.nonces(users[0]);
        _revertsAtomically(t, abi.encodeWithSelector(Arb.Unauthorized.selector));
        _revertsAtomically(oldLoanAssetTrade, abi.encodeWithSelector(Arb.InvalidNonce.selector));
        assertEq(_executeAs(keepers[1], t), 90);

        // Revoking the original asset does not revoke the new one, but invalidates pending calldata
        // across all assets belonging to this user.
        vm.prank(users[0]);
        arb.revokeRules(address(tokens[0]));
        _revertsAtomicallyAs(keepers[1], t, abi.encodeWithSelector(Arb.InvalidNonce.selector));
        t.nonce = arb.nonces(users[0]);
        assertEq(_executeAs(users[0], t), 90);
        assertEq(tokens[index].balanceOf(users[0]), WALLET_BALANCE + 180);
        assertEq(tokens[index].balanceOf(operator), 20);
        assertEq(tokens[0].balanceOf(users[0]), WALLET_BALANCE);
        assertEq(arb.nonces(users[1]), 4);
        _assertNoApprovalsOrLock();
    }

    function _revertsAtomically(Arb.Trade memory t, bytes memory reason) internal {
        _revertsAtomicallyAs(keepers[0], t, reason);
    }

    function _revertsAtomicallyAs(address sender, Arb.Trade memory t, bytes memory reason) internal {
        bytes32 beforeState = _accountingDigest();
        vm.prank(sender);
        vm.expectRevert(reason);
        arb.executeArbitrage(t);
        assertEq(_accountingDigest(), beforeState, "revert left accounting changes");
        _assertNoApprovalsOrLock();
    }
}
