// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {FlashLoanArbitrage as Arb} from "../src/FlashLoanArbitrage.sol";
import {TokenOps} from "../src/libraries/TokenOps.sol";
import {IV4Manager} from "../src/interfaces/Protocols.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockLender} from "./mocks/MockLender.sol";
import {MockRouter} from "./mocks/MockRouter.sol";
import {MockV4Manager} from "./mocks/MockV4Manager.sol";

contract FlashLoanArbitrageTest is Test {
    Arb internal arb;
    MockERC20 internal a;
    MockERC20 internal b;
    MockERC20 internal c;
    MockERC20 internal d;
    MockLender internal morpho;
    MockLender internal balancer;
    MockLender internal aave;
    MockRouter internal router;
    MockV4Manager internal manager;
    address internal admin = makeAddr("admin");
    address internal user = makeAddr("user");
    address internal keeper = makeAddr("keeper");
    address internal stranger = makeAddr("stranger");
    uint256 internal constant AMOUNT = 1_000e6;

    function setUp() public {
        a = new MockERC20("A", 6);
        b = new MockERC20("B", 18);
        c = new MockERC20("C", 8);
        d = new MockERC20("D", 18);
        morpho = new MockLender();
        balancer = new MockLender();
        aave = new MockLender();
        router = new MockRouter();
        manager = new MockV4Manager();
        arb = new Arb(admin);
        vm.startPrank(admin);
        arb.configureLender(Arb.Lender.Morpho, address(morpho));
        arb.configureLender(Arb.Lender.Balancer, address(balancer));
        arb.configureLender(Arb.Lender.Aave, address(aave));
        arb.setVenue(Arb.Venue.V2, address(router), true);
        arb.setVenue(Arb.Venue.V3, address(router), true);
        arb.setVenue(Arb.Venue.V4, address(manager), true);
        arb.setPaused(false);
        vm.stopPrank();
        vm.startPrank(user);
        arb.setRules(address(a), _rules());
        arb.setRouteToken(address(b), true);
        arb.setRouteToken(address(c), true);
        arb.setRouteToken(address(d), true);
        vm.stopPrank();
        a.mint(address(morpho), 1e24);
        a.mint(address(balancer), 1e24);
        a.mint(address(aave), 1e24);
        a.mint(address(router), 1e30);
        b.mint(address(router), 1e30);
        c.mint(address(router), 1e30);
        d.mint(address(router), 1e30);
        a.mint(address(manager), 1e30);
        b.mint(address(manager), 1e30);
        router.setRate(address(a), address(b), 1e12, 1);
        router.setRate(address(b), address(a), 11, 10e12);
        router.setRate(address(b), address(c), 1, 1e10);
        router.setRate(address(c), address(a), 11, 1000);
        router.setRate(address(c), address(d), 1e10, 1);
        router.setRate(address(d), address(a), 11, 10e12);
        vm.txGasPrice(1 gwei);
    }

    function _rules() internal view returns (Arb.Rules memory) {
        return Arb.Rules(keeper, 1e6, 1e24, 50e6, 100 gwei, true);
    }

    function _trade(Arb.Lender kind, uint256 legs) internal view returns (Arb.Trade memory t) {
        t.user = user;
        t.loanToken = address(a);
        t.lender = kind;
        t.amount = AMOUNT;
        t.maxLoanFee = 1e6;
        t.minNetProfit = 1e6;
        t.cost = 10e6;
        t.deadline = block.timestamp + 60;
        t.validUntilBlock = block.number + 1;
        t.nonce = arb.nonces(user);
        t.legs = new Arb.Leg[](legs);
        t.legs[0] = _leg(address(a), address(b));
        if (legs == 2) {
            t.legs[1] = _leg(address(b), address(a));
        } else {
            t.legs[1] = _leg(address(b), address(c));
            if (legs == 3) {
                t.legs[2] = _leg(address(c), address(a));
            } else {
                t.legs[2] = _leg(address(c), address(d));
                t.legs[3] = _leg(address(d), address(a));
            }
        }
    }

    function _leg(address from, address to) internal view returns (Arb.Leg memory) {
        return Arb.Leg(Arb.Venue.V2, address(router), from, to, 1, bytes(""));
    }

    function _execute(Arb.Trade memory t) internal returns (uint256) {
        vm.prank(keeper);
        return arb.executeArbitrage(t);
    }

    function _expectRevertTrade(bytes4 selector, Arb.Trade memory t) internal {
        vm.expectRevert(selector);
        _execute(t);
    }

    function _expectRevertTrade(bytes memory reason, Arb.Trade memory t) internal {
        vm.expectRevert(reason);
        _execute(t);
    }

    function _assertClean(uint256 initial) internal view {
        assertEq(a.balanceOf(address(arb)), initial);
        assertEq(b.balanceOf(address(arb)), 0);
        assertEq(a.allowance(address(arb), address(morpho)), 0);
        assertEq(a.allowance(address(arb), address(aave)), 0);
        assertEq(a.allowance(address(arb), address(router)), 0);
        assertEq(b.allowance(address(arb), address(router)), 0);
        assertEq(uint256(arb.phase()), uint256(Arb.Phase.Idle));
    }

    function test_MorphoRepaysAndSplitsAfterCosts() public {
        uint256 beforeLender = a.balanceOf(address(morpho));
        uint256 userProfit = _execute(_trade(Arb.Lender.Morpho, 2));
        assertEq(userProfit, 80e6);
        assertEq(a.balanceOf(user), 80e6);
        assertEq(a.balanceOf(admin), 10e6);
        assertEq(a.balanceOf(keeper), 10e6);
        assertEq(a.balanceOf(address(morpho)), beforeLender);
        assertEq(morpho.loans(), 1);
        _assertClean(0);
    }

    function test_BalancerPushRepaymentIncludesFee() public {
        balancer.configure(5e5, 0);
        uint256 beforeLender = a.balanceOf(address(balancer));
        assertEq(_execute(_trade(Arb.Lender.Balancer, 2)), 79_550_000);
        assertEq(a.balanceOf(address(balancer)), beforeLender + 5e5);
        _assertClean(0);
    }

    function test_AavePullRepaymentIncludesFee() public {
        aave.configure(5e5, 0);
        uint256 beforeLender = a.balanceOf(address(aave));
        assertEq(_execute(_trade(Arb.Lender.Aave, 2)), 79_550_000);
        assertEq(a.balanceOf(address(aave)), beforeLender + 5e5);
        _assertClean(0);
    }

    function test_ThreeAndFourLegs() public {
        assertEq(_execute(_trade(Arb.Lender.Morpho, 3)), 80e6);
        assertEq(_execute(_trade(Arb.Lender.Morpho, 4)), 80e6);
        _assertClean(0);
    }

    function test_V3IgnoresLyingReturnValue() public {
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        for (uint256 i; i < 2; ++i) {
            t.legs[i].venue = Arb.Venue.V3;
            t.legs[i].data = abi.encode(uint24(3000));
        }
        assertEq(_execute(t), 80e6);
        _assertClean(0);
    }

    function test_BelowThresholdRollsBackLoanSwapsPayoutAndNonce() public {
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        t.minNetProfit = 80e6 + 1;
        uint256 beforeLender = a.balanceOf(address(morpho));
        uint256 beforeRouter = b.balanceOf(address(router));
        _expectRevertTrade(abi.encodeWithSelector(Arb.InsufficientProfit.selector, 80e6, 80e6 + 1), t);
        assertEq(a.balanceOf(address(morpho)), beforeLender);
        assertEq(b.balanceOf(address(router)), beforeRouter);
        assertEq(arb.nonces(user), t.nonce);
        assertEq(a.balanceOf(user), 0);
        assertEq(a.balanceOf(keeper), 0);
        _assertClean(0);
    }

    function test_ExactThresholdSucceeds() public {
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        t.minNetProfit = 80e6;
        assertEq(_execute(t), 80e6);
    }

    function test_UserMinimumCannotBeLoweredByKeeper() public {
        Arb.Rules memory r = _rules();
        r.minNetProfit = 81e6;
        vm.prank(user);
        arb.setRules(address(a), r);
        _expectRevertTrade(
            abi.encodeWithSelector(Arb.InsufficientProfit.selector, 80e6, 81e6), _trade(Arb.Lender.Morpho, 2)
        );
    }

    function test_DonationsCannotSubsidizeLosingTrade() public {
        a.mint(address(arb), 1e24);
        router.setRate(address(b), address(a), 9, 10e12);
        _expectRevertTrade(
            abi.encodeWithSelector(Arb.InsufficientProfit.selector, 0, 1e6), _trade(Arb.Lender.Morpho, 2)
        );
        _assertClean(1e24);
    }

    function test_IdleBalanceAndIntermediateDustPreserved() public {
        a.mint(address(arb), 77);
        b.mint(address(arb), 99);
        assertEq(_execute(_trade(Arb.Lender.Morpho, 2)), 80e6);
        assertEq(a.balanceOf(address(arb)), 77);
        assertEq(b.balanceOf(address(arb)), 99);
    }

    function test_FlashFeeBound() public {
        aave.configure(2e6, 0);
        _expectRevertTrade(Arb.FeeTooHigh.selector, _trade(Arb.Lender.Aave, 2));
    }

    function test_CostsExhaustProfit() public {
        router.setRate(address(b), address(a), 1001, 1000e12);
        _expectRevertTrade(
            abi.encodeWithSelector(Arb.InsufficientProfit.selector, 0, 1e6), _trade(Arb.Lender.Morpho, 2)
        );
    }

    function test_RouterFailureRollsBack() public {
        router.setBehavior(false, true, false);
        _expectRevertTrade(bytes("venue failed"), _trade(Arb.Lender.Morpho, 2));
        _assertClean(0);
    }

    function test_PartialSpendRejected() public {
        router.setBehavior(true, false, false);
        _expectRevertTrade(Arb.PartialSwap.selector, _trade(Arb.Lender.Morpho, 2));
    }

    function test_SlippageEnforcedEvenIfRouterIgnoresIt() public {
        router.setBehavior(false, false, true);
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        t.legs[1].minAmountOut = 2000e6;
        _expectRevertTrade(Arb.Slippage.selector, t);
    }

    function test_NoReturnAndResetApprovalTokens() public {
        a.setBehavior(false, true, true, false);
        b.setBehavior(false, true, true, false);
        _execute(_trade(Arb.Lender.Aave, 2));
        _execute(_trade(Arb.Lender.Aave, 2));
        _assertClean(0);
        a.mint(address(arb), 100);
        a.setBehavior(false, true, true, false);
        vm.startPrank(admin);
        arb.setPaused(true);
        arb.recoverToken(address(a), 100);
        vm.stopPrank();
        assertEq(a.balanceOf(address(arb)), 0);
    }

    function test_FalseReturningTokenRejected() public {
        a.setBehavior(true, false, false, false);
        _expectRevertTrade(
            abi.encodeWithSelector(TokenOps.TokenCallFailed.selector, address(a)),
            _trade(Arb.Lender.Morpho, 2)
        );
    }

    function test_UserPayoutFailureRollsBackCompletedLoanAndAllOtherPayouts() public {
        a.setBlockedRecipient(user);
        Arb.Trade memory t = _trade(Arb.Lender.Aave, 2);
        uint256 beforeLender = a.balanceOf(address(aave));
        _expectRevertTrade(abi.encodeWithSelector(TokenOps.TokenCallFailed.selector, address(a)), t);
        assertEq(a.balanceOf(address(aave)), beforeLender);
        assertEq(aave.loans(), 0);
        assertEq(a.balanceOf(user), 0);
        assertEq(a.balanceOf(keeper), 0);
        assertEq(a.balanceOf(admin), 0);
        assertEq(arb.nonces(user), t.nonce);
        _assertClean(0);
    }

    function testFuzz_ThresholdFailureIsAtomic(uint96 rawProfit, uint96 rawDust) public {
        uint256 profit = bound(uint256(rawProfit), 20e6, 1e12);
        uint256 dust = uint256(rawDust);
        a.mint(address(arb), dust);
        router.setRate(address(a), address(b), 1, 1);
        router.setRate(address(b), address(a), AMOUNT + profit, AMOUNT);
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        uint256 expected = profit - profit / 10 - t.cost;
        t.minNetProfit = expected + 1;
        uint256 beforeLender = a.balanceOf(address(morpho));
        uint256 beforeRouter = a.balanceOf(address(router));
        _expectRevertTrade(abi.encodeWithSelector(Arb.InsufficientProfit.selector, expected, expected + 1), t);
        assertEq(a.balanceOf(address(morpho)), beforeLender);
        assertEq(a.balanceOf(address(router)), beforeRouter);
        assertEq(arb.nonces(user), t.nonce);
        assertEq(a.balanceOf(user), 0);
        _assertClean(dust);
    }

    function test_FeeOnTransferLoanRejected() public {
        a.setBehavior(false, false, false, true);
        _expectRevertTrade(Arb.LoanNotReceived.selector, _trade(Arb.Lender.Morpho, 2));
    }

    function test_DirectCallbacksAndV4SpoofRejected() public {
        vm.expectRevert(Arb.InvalidCallback.selector);
        arb.onMorphoFlashLoan(1, bytes(""));
        vm.expectRevert(Arb.InvalidCallback.selector);
        arb.executeOperation(address(a), 1, 0, address(arb), bytes(""));
        vm.expectRevert(Arb.InvalidCallback.selector);
        arb.receiveFlashLoan(new address[](0), new uint256[](0), new uint256[](0), bytes(""));
        vm.expectRevert(Arb.InvalidCallback.selector);
        arb.unlockCallback(bytes(""));
    }

    function test_ForgedCallbackData() public {
        morpho.configure(0, 4);
        _expectRevertTrade(Arb.InvalidCallback.selector, _trade(Arb.Lender.Morpho, 2));
    }

    function test_CallbackWrongAmount() public {
        morpho.configure(0, 5);
        _expectRevertTrade(Arb.InvalidCallback.selector, _trade(Arb.Lender.Morpho, 2));
    }

    function test_AaveWrongInitiator() public {
        aave.configure(0, 7);
        _expectRevertTrade(Arb.InvalidCallback.selector, _trade(Arb.Lender.Aave, 2));
    }

    function test_AaveWrongAsset() public {
        aave.configure(0, 6);
        _expectRevertTrade(Arb.InvalidCallback.selector, _trade(Arb.Lender.Aave, 2));
    }

    function test_BalancerWrongArrayLengths() public {
        balancer.configure(0, 10);
        _expectRevertTrade(Arb.InvalidCallback.selector, _trade(Arb.Lender.Balancer, 2));
        balancer.configure(0, 11);
        _expectRevertTrade(Arb.InvalidCallback.selector, _trade(Arb.Lender.Balancer, 2));
    }

    function test_RepeatedCallbackRejected() public {
        morpho.configure(0, 3);
        _expectRevertTrade(Arb.InvalidCallback.selector, _trade(Arb.Lender.Morpho, 2));
    }

    function test_NoCallbackRejected() public {
        morpho.configure(0, 1);
        _expectRevertTrade(Arb.InvalidCallback.selector, _trade(Arb.Lender.Morpho, 2));
    }

    function test_NoRepaymentRejected() public {
        morpho.configure(0, 2);
        _expectRevertTrade(Arb.LoanNotRepaid.selector, _trade(Arb.Lender.Morpho, 2));
    }

    function test_ShortLoanRejected() public {
        morpho.configure(0, 8);
        _expectRevertTrade(Arb.LoanNotReceived.selector, _trade(Arb.Lender.Morpho, 2));
    }

    function test_RouterCannotReenterOrChangeRules() public {
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        router.setReentry(address(arb), abi.encodeCall(arb.executeArbitrage, (t)));
        _execute(t);
        assertFalse(router.reentrySucceeded());
        router.setReentry(address(arb), abi.encodeCall(arb.setRouteToken, (address(b), true)));
        _execute(_trade(Arb.Lender.Morpho, 2));
        assertFalse(router.reentrySucceeded());
    }

    function test_TokenCannotReenter() public {
        a.setReentry(address(arb), abi.encodeCall(arb.invalidateNonce, ()));
        _execute(_trade(Arb.Lender.Morpho, 2));
        assertFalse(a.reentrySucceeded());
    }

    function test_PausedAndUnauthorized() public {
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        vm.prank(stranger);
        vm.expectRevert(Arb.Unauthorized.selector);
        arb.executeArbitrage(t);
        vm.prank(admin);
        arb.setPaused(true);
        _expectRevertTrade(Arb.Paused.selector, t);
    }

    function test_ReplayAndUserRevocation() public {
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        _execute(t);
        _expectRevertTrade(Arb.InvalidNonce.selector, t);
        vm.prank(user);
        arb.revokeRules(address(a));
        _expectRevertTrade(Arb.Unauthorized.selector, _trade(Arb.Lender.Morpho, 2));
    }

    function test_RuleChangeInvalidatesPendingTrade() public {
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        vm.prank(user);
        arb.setRouteToken(address(b), true);
        _expectRevertTrade(Arb.InvalidNonce.selector, t);
    }

    function test_ExpiredTimestampAndBlock() public {
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        t.deadline = block.timestamp - 1;
        _expectRevertTrade(Arb.Expired.selector, t);
        t.deadline = block.timestamp + 1;
        t.validUntilBlock = block.number - 1;
        _expectRevertTrade(Arb.Expired.selector, t);
    }

    function test_MaximumValidityAndCostAndAmountAndGas() public {
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        t.validUntilBlock = block.number + 6;
        _expectRevertTrade(Arb.InvalidTrade.selector, t);
        t.validUntilBlock = block.number;
        t.cost = 50e6 + 1;
        _expectRevertTrade(Arb.InvalidTrade.selector, t);
        t.cost = 0;
        t.amount = 1e24 + 1;
        _expectRevertTrade(Arb.InvalidTrade.selector, t);
        t.amount = AMOUNT;
        vm.txGasPrice(101 gwei);
        _expectRevertTrade(Arb.InvalidTrade.selector, t);
    }

    function test_DisallowedOrDisconnectedRoute() public {
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        t.legs[1].tokenIn = address(c);
        _expectRevertTrade(Arb.InvalidRoute.selector, t);
        t = _trade(Arb.Lender.Morpho, 2);
        t.legs[0].target = stranger;
        _expectRevertTrade(Arb.InvalidRoute.selector, t);
        t = _trade(Arb.Lender.Morpho, 2);
        t.legs[1].tokenOut = address(c);
        _expectRevertTrade(Arb.InvalidRoute.selector, t);
        vm.prank(user);
        arb.setRouteToken(address(b), false);
        _expectRevertTrade(Arb.InvalidRoute.selector, _trade(Arb.Lender.Morpho, 2));
    }

    function test_InvalidLegCountZeroMinimumAndRepeatedTokens() public {
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        t.legs = new Arb.Leg[](1);
        _expectRevertTrade(Arb.InvalidRoute.selector, t);
        t.legs = new Arb.Leg[](5);
        _expectRevertTrade(Arb.InvalidRoute.selector, t);
        t = _trade(Arb.Lender.Morpho, 2);
        t.legs[0].minAmountOut = 0;
        _expectRevertTrade(Arb.InvalidRoute.selector, t);
        t = _trade(Arb.Lender.Morpho, 4);
        t.legs[2].tokenOut = address(b);
        t.legs[3].tokenIn = address(b);
        _expectRevertTrade(Arb.InvalidRoute.selector, t);
    }

    function _v4Trade() internal view returns (Arb.Trade memory t) {
        t = _trade(Arb.Lender.Morpho, 2);
        (address lo, address hi) =
            address(a) < address(b) ? (address(a), address(b)) : (address(b), address(a));
        IV4Manager.PoolKey memory key = IV4Manager.PoolKey(lo, hi, 3000, 60, address(0));
        t.legs[0] =
            Arb.Leg(Arb.Venue.V4, address(manager), address(a), address(b), 1, abi.encode(key, bytes("")));
    }

    function test_V4SettlementAndBothDeltaDirections() public {
        manager.configure(1e12, 1, 0);
        assertEq(_execute(_v4Trade()), 80e6);
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        t.legs[1].venue = Arb.Venue.V4;
        t.legs[1].target = address(manager);
        t.legs[1].data = _v4Trade().legs[0].data;
        manager.configure(11, 10e12, 0);
        assertEq(_execute(t), 80e6);
        _assertClean(0);
    }

    function test_V4MissingTamperedAndDuplicateCallbacks() public {
        for (uint256 mode = 1; mode <= 3; ++mode) {
            manager.configure(1e12, 1, mode);
            _expectRevertTrade(Arb.InvalidCallback.selector, _v4Trade());
        }
    }

    function test_V4PartialInputAndWrongSettlement() public {
        manager.configure(1e12, 1, 4);
        _expectRevertTrade(Arb.PartialSwap.selector, _v4Trade());
        manager.configure(1e12, 1, 5);
        _expectRevertTrade(Arb.PartialSwap.selector, _v4Trade());
    }

    function test_V4UnreviewedHookRejectedThenAllowed() public {
        Arb.Trade memory t = _v4Trade();
        (IV4Manager.PoolKey memory key,) = abi.decode(t.legs[0].data, (IV4Manager.PoolKey, bytes));
        key.hooks = address(router);
        t.legs[0].data = abi.encode(key, bytes("hook-data"));
        _expectRevertTrade(Arb.InvalidRoute.selector, t);
        vm.startPrank(admin);
        arb.setPaused(true);
        arb.setHook(address(router), true);
        arb.setPaused(false);
        vm.stopPrank();
        manager.configure(1e12, 1, 0);
        assertEq(_execute(t), 80e6);
    }

    function test_OwnerIsExplicitAndDependenciesMayBeAbsentAtDeployment() public {
        Arb fresh = new Arb(admin);
        assertEq(fresh.owner(), admin);
        assertTrue(fresh.paused());
        assertEq(fresh.operator(), admin);
        assertEq(fresh.lenders(Arb.Lender.Morpho), address(0));
        assertLe(address(fresh).code.length, 24_576);
        vm.expectRevert(Arb.InvalidConfiguration.selector);
        new Arb(address(0));
    }

    function test_LenderConfigurationOneTimeAndOwnerOnly() public {
        vm.prank(stranger);
        vm.expectRevert(Arb.Unauthorized.selector);
        arb.configureLender(Arb.Lender.Morpho, address(morpho));
        vm.startPrank(admin);
        arb.setPaused(true);
        vm.expectRevert(Arb.AlreadyConfigured.selector);
        arb.configureLender(Arb.Lender.Morpho, address(morpho));
        vm.stopPrank();
    }

    function test_UnsetLenderClearlyFails() public {
        Arb fresh = new Arb(admin);
        vm.startPrank(admin);
        fresh.setVenue(Arb.Venue.V2, address(router), true);
        fresh.setPaused(false);
        vm.stopPrank();
        vm.startPrank(user);
        fresh.setRules(address(a), _rules());
        fresh.setRouteToken(address(b), true);
        vm.stopPrank();
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        t.nonce = fresh.nonces(user);
        vm.prank(keeper);
        vm.expectRevert(Arb.NotConfigured.selector);
        fresh.executeArbitrage(t);
    }

    function test_TwoStepOwnershipAndRecovery() public {
        vm.prank(admin);
        arb.transferOwnership(stranger);
        assertEq(arb.owner(), admin);
        vm.prank(user);
        vm.expectRevert(Arb.Unauthorized.selector);
        arb.acceptOwnership();
        vm.prank(stranger);
        arb.acceptOwnership();
        assertEq(arb.owner(), stranger);
        a.mint(address(arb), 100);
        vm.startPrank(stranger);
        vm.expectRevert(Arb.InvalidConfiguration.selector);
        arb.recoverToken(address(a), 100);
        arb.setPaused(true);
        arb.recoverToken(address(a), 100);
        vm.stopPrank();
        assertEq(a.balanceOf(stranger), 100);
    }

    function testFuzz_ProfitConservationAndRounding(
        uint96 rawAmount,
        uint96 rawProfit,
        uint96 rawCost,
        uint8 rawLender
    ) public {
        uint256 amount = bound(uint256(rawAmount), 1, 1e18);
        uint256 profit = bound(uint256(rawProfit), 2e6, 1e12);
        uint256 cost = bound(uint256(rawCost), 0, profit - profit / 10 - 1e6);
        Arb.Rules memory r = _rules();
        r.maxCost = profit;
        vm.prank(user);
        arb.setRules(address(a), r);
        Arb.Trade memory t = _trade(Arb.Lender(rawLender % 3), 2);
        t.amount = amount;
        t.cost = cost;
        t.maxLoanFee = 0;
        router.setRate(address(a), address(b), 1, 1);
        router.setRate(address(b), address(a), amount + profit, amount);
        uint256 beforeLender = a.balanceOf(arb.lenders(t.lender));
        uint256 received = _execute(t);
        assertEq(received, profit - profit / 10 - cost);
        assertEq(a.balanceOf(admin), profit / 10);
        assertEq(a.balanceOf(keeper), cost);
        assertEq(a.balanceOf(user) + a.balanceOf(admin) + a.balanceOf(keeper), profit);
        assertEq(a.balanceOf(arb.lenders(t.lender)), beforeLender);
        _assertClean(0);
    }

    /// The operator share is 10% of gross profit, whatever reimbursement the caller declares.
    function test_SelfDeclaredCostCannotReduceOperatorShare() public {
        Arb.Rules memory r = _rules();
        r.executor = user;
        r.maxCost = type(uint256).max;
        vm.prank(user);
        arb.setRules(address(a), r);
        // Gross profit is 100e6. Declaring almost all of it as cost is refused, not paid to the caller.
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        t.cost = 100e6 - 1;
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(Arb.InsufficientProfit.selector, 0, 1e6));
        arb.executeArbitrage(t);
        // One unit above what the user's 90% can carry with their own minimum is refused too.
        t.cost = 89e6 + 1;
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(Arb.InsufficientProfit.selector, 1e6 - 1, 1e6));
        arb.executeArbitrage(t);
        // The largest cost the user's share can carry still leaves the operator its full 10%.
        t.cost = 89e6;
        vm.prank(user);
        assertEq(arb.executeArbitrage(t), 1e6);
        assertEq(a.balanceOf(admin), 10e6);
        assertEq(a.balanceOf(user), 90e6);
        _assertClean(0);
    }

    function test_KeeperCostComesOutOfUserShareOnly() public {
        Arb.Trade memory t = _trade(Arb.Lender.Morpho, 2);
        t.cost = 0;
        assertEq(_execute(t), 90e6);
        assertEq(a.balanceOf(admin), 10e6);
        t = _trade(Arb.Lender.Morpho, 2);
        t.cost = 50e6;
        assertEq(_execute(t), 40e6);
        assertEq(a.balanceOf(admin), 20e6);
        assertEq(a.balanceOf(keeper), 50e6);
        assertEq(a.balanceOf(user), 130e6);
        _assertClean(0);
    }

    function test_LenderSlotCorrectableOnlyBeforeFirstUnpause() public {
        Arb fresh = new Arb(admin);
        vm.startPrank(admin);
        // Two addresses pasted into each other's slot.
        fresh.configureLender(Arb.Lender.Morpho, address(aave));
        fresh.configureLender(Arb.Lender.Aave, address(morpho));
        vm.expectRevert(Arb.InvalidConfiguration.selector);
        fresh.configureLender(Arb.Lender.Morpho, address(morpho));
        fresh.configureLender(Arb.Lender.Aave, address(0));
        assertEq(fresh.lenders(Arb.Lender.Aave), address(0));
        fresh.configureLender(Arb.Lender.Morpho, address(morpho));
        fresh.configureLender(Arb.Lender.Aave, address(aave));
        assertEq(fresh.lenders(Arb.Lender.Morpho), address(morpho));
        assertEq(fresh.lenders(Arb.Lender.Aave), address(aave));
        // Bad targets stay refused while correction is open.
        vm.expectRevert(Arb.InvalidConfiguration.selector);
        fresh.configureLender(Arb.Lender.Balancer, address(fresh));
        vm.expectRevert(Arb.InvalidConfiguration.selector);
        fresh.configureLender(Arb.Lender.Balancer, stranger);
        assertFalse(fresh.lendersLocked());

        // The first unpause locks every configured slot for good, also across later pauses.
        fresh.setPaused(false);
        assertTrue(fresh.lendersLocked());
        vm.expectRevert(Arb.InvalidConfiguration.selector);
        fresh.configureLender(Arb.Lender.Balancer, address(balancer));
        fresh.setPaused(true);
        assertTrue(fresh.lendersLocked());
        vm.expectRevert(Arb.AlreadyConfigured.selector);
        fresh.configureLender(Arb.Lender.Morpho, address(balancer));
        vm.expectRevert(Arb.AlreadyConfigured.selector);
        fresh.configureLender(Arb.Lender.Aave, address(0));
        // A slot left empty can still be installed once, never cleared or replaced.
        vm.expectRevert(Arb.InvalidConfiguration.selector);
        fresh.configureLender(Arb.Lender.Balancer, address(0));
        vm.expectRevert(Arb.InvalidConfiguration.selector);
        fresh.configureLender(Arb.Lender.Balancer, address(morpho));
        fresh.configureLender(Arb.Lender.Balancer, address(balancer));
        vm.expectRevert(Arb.AlreadyConfigured.selector);
        fresh.configureLender(Arb.Lender.Balancer, address(manager));
        vm.stopPrank();
        assertEq(fresh.lenders(Arb.Lender.Balancer), address(balancer));
    }

    /// Tokens such as mainnet BNB revert on approve(spender, 0).
    function test_ZeroApprovalRejectingTokensAsLoanAndRouteInput() public {
        a.setRejectZeroApproval(true);
        b.setRejectZeroApproval(true);
        assertEq(_execute(_trade(Arb.Lender.Morpho, 2)), 80e6);
        assertEq(_execute(_trade(Arb.Lender.Aave, 2)), 80e6);
        assertEq(_execute(_trade(Arb.Lender.Balancer, 3)), 80e6);
        _assertClean(0);
    }

    /// A leftover allowance is still cleared, and fails closed when the token refuses the reset.
    function test_LeftoverAllowanceIsResetOrFailsClosed() public {
        vm.prank(address(arb));
        a.approve(address(router), 7);
        assertEq(_execute(_trade(Arb.Lender.Morpho, 2)), 80e6);
        _assertClean(0);
        vm.prank(address(arb));
        a.approve(address(router), 7);
        a.setRejectZeroApproval(true);
        _expectRevertTrade(
            abi.encodeWithSelector(TokenOps.TokenCallFailed.selector, address(a)),
            _trade(Arb.Lender.Morpho, 2)
        );
    }

    /// Payouts are pushed: an operator the loan token refuses stops trades until the owner replaces it.
    function test_OperatorRefusedByTokenBlocksUntilOwnerReplacesIt() public {
        a.setBlockedRecipient(admin);
        _expectRevertTrade(
            abi.encodeWithSelector(TokenOps.TokenCallFailed.selector, address(a)),
            _trade(Arb.Lender.Morpho, 2)
        );
        vm.startPrank(admin);
        arb.setPaused(true);
        arb.setOperator(stranger);
        arb.setPaused(false);
        vm.stopPrank();
        assertEq(_execute(_trade(Arb.Lender.Morpho, 2)), 80e6);
        assertEq(a.balanceOf(stranger), 10e6);
        assertEq(a.balanceOf(admin), 0);
        _assertClean(0);
    }
}
