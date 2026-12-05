// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {FlashLoanArbitrage as Arb} from "src/FlashLoanArbitrage.sol";
import {IV4Manager} from "src/interfaces/Protocols.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockLender} from "../mocks/MockLender.sol";
import {MockRouter} from "../mocks/MockRouter.sol";
import {MockV4Manager} from "../mocks/MockV4Manager.sol";

/// @dev Offline protocol fixtures. Rates are in raw units, independent of token decimals.
/// Every route has distinct intermediate tokens and at most one V4 leg, in any position.
abstract contract ArbitragePropertyFixture is Test {
    uint256 internal constant LIQUIDITY = 1e50;
    uint256 internal constant WALLET_BALANCE = 1e24;
    Arb internal arb;
    MockERC20[4] internal tokens;
    MockLender[3] internal providers;
    MockRouter internal router;
    MockV4Manager internal manager;
    address[2] internal users;
    address[2] internal keepers;
    address[2] internal owners;
    address internal operator;
    address internal outsider;

    function _deployFixture() internal {
        owners = [makeAddr("property-owner"), makeAddr("property-next-owner")];
        users = [makeAddr("property-alice"), makeAddr("property-bob")];
        keepers = [makeAddr("property-keeper-alice"), makeAddr("property-keeper-bob")];
        operator = makeAddr("property-operator");
        outsider = makeAddr("property-outsider");
        tokens[0] = new MockERC20("LOAN", 6);
        tokens[1] = new MockERC20("MID18", 18);
        tokens[2] = new MockERC20("MID8", 8);
        tokens[3] = new MockERC20("MID6", 6);
        router = new MockRouter();
        manager = new MockV4Manager();
        arb = new Arb(owners[0]);
        vm.startPrank(owners[0]);
        for (uint256 i; i < 3; ++i) {
            providers[i] = new MockLender();
            arb.configureLender(Arb.Lender(i), address(providers[i]));
            tokens[0].mint(address(providers[i]), LIQUIDITY);
        }
        arb.setVenue(Arb.Venue.V2, address(router), true);
        arb.setVenue(Arb.Venue.V3, address(router), true);
        arb.setVenue(Arb.Venue.V4, address(manager), true);
        arb.setOperator(operator);
        arb.setPaused(false);
        vm.stopPrank();
        for (uint256 i; i < 4; ++i) {
            tokens[i].mint(address(router), LIQUIDITY);
            tokens[i].mint(address(manager), LIQUIDITY);
            for (uint256 j; j < 2; ++j) {
                tokens[i].mint(users[j], WALLET_BALANCE);
            }
        }
        for (uint256 i; i < 2; ++i) {
            vm.startPrank(users[i]);
            arb.setRules(address(tokens[0]), _defaultRules(keepers[i]));
            for (uint256 j = 1; j < 4; ++j) {
                arb.setRouteToken(address(tokens[j]), true);
            }
            vm.stopPrank();
        }
        vm.txGasPrice(1 gwei);
    }

    function _defaultRules(address executor) internal pure returns (Arb.Rules memory) {
        return Arb.Rules(executor, 1, type(uint128).max, type(uint128).max, 100 gwei, true);
    }

    function _makeTrade(
        uint256 userIndex,
        uint256 amount,
        uint256 cost,
        uint256 lender,
        uint256 legCount,
        uint256 venueSeed
    ) internal view returns (Arb.Trade memory t) {
        t.user = users[userIndex];
        t.loanToken = address(tokens[0]);
        t.lender = Arb.Lender(lender);
        t.amount = amount;
        t.cost = cost;
        t.minNetProfit = 1;
        t.deadline = block.timestamp;
        t.validUntilBlock = block.number;
        t.nonce = arb.nonces(t.user);
        t.legs = new Arb.Leg[](legCount);
        uint256 v4Position = venueSeed % (legCount + 1); // legCount means no V4 leg.
        for (uint256 i; i < legCount; ++i) {
            address tokenIn = address(tokens[i]);
            address tokenOut = address(tokens[i + 1 == legCount ? 0 : i + 1]);
            Arb.Venue venue = i == v4Position ? Arb.Venue.V4 : Arb.Venue((venueSeed >> (i + 8)) % 2);
            bytes memory data;
            if (venue == Arb.Venue.V3) data = abi.encode(uint24(3000));
            if (venue == Arb.Venue.V4) {
                (address lo, address hi) = tokenIn < tokenOut ? (tokenIn, tokenOut) : (tokenOut, tokenIn);
                data = abi.encode(IV4Manager.PoolKey(lo, hi, 3000, 60, address(0)), bytes(""));
            }
            t.legs[i] = Arb.Leg(
                venue, venue == Arb.Venue.V4 ? address(manager) : address(router), tokenIn, tokenOut, 1, data
            );
        }
    }

    /// @dev The last leg pays `output`; every earlier leg preserves the raw amount.
    /// Mock multiplication stays below uint256 for the <= uint128 domain used by the tests.
    function _price(Arb.Trade memory t, uint256 output) internal {
        for (uint256 i; i < t.legs.length; ++i) {
            Arb.Leg memory leg = t.legs[i];
            uint256 n = i + 1 == t.legs.length ? output : t.amount;
            if (leg.venue == Arb.Venue.V4) manager.configure(n, t.amount, 0);
            else router.setRate(leg.tokenIn, leg.tokenOut, n, t.amount);
        }
    }

    /// @dev Independent model of the payout split: the operator takes 10% of measured gross profit
    /// (route output minus principal and actual lender fee); the declared cost is paid from the
    /// user's remaining 90%. Reverts in the model when nothing would be left for the user.
    function _split(uint256 gross, uint256 cost) internal pure returns (uint256 operatorShare, uint256 user) {
        operatorShare = gross / 10;
        user = gross - operatorShare - cost;
    }

    /// @dev Smallest margin above `cost` that still leaves the user at least one unit.
    function _minNet(uint256 cost) internal pure returns (uint256) {
        return cost / 9 + 2;
    }

    function _executeAs(address sender, Arb.Trade memory t) internal returns (uint256) {
        vm.prank(sender);
        return arb.executeArbitrage(t);
    }

    /// @dev Snapshot includes all value holders, approvals, supply, loan counts and user nonces.
    /// Used to prove failed transactions undo swaps, repayments and earlier payouts together.
    function _accountingDigest() internal view returns (bytes32 digest) {
        address[14] memory accounts = _accounts();
        digest = keccak256(abi.encode(arb.phase(), arb.nonces(users[0]), arb.nonces(users[1])));
        for (uint256 i; i < 4; ++i) {
            digest = keccak256(abi.encode(digest, tokens[i].totalSupply()));
            for (uint256 j; j < accounts.length; ++j) {
                digest = keccak256(abi.encode(digest, tokens[i].balanceOf(accounts[j])));
                digest = keccak256(abi.encode(digest, tokens[i].allowance(address(arb), accounts[j])));
            }
        }
        for (uint256 i; i < 3; ++i) {
            digest = keccak256(abi.encode(digest, providers[i].loans()));
        }
    }

    function _accounts() internal view returns (address[14] memory accounts) {
        accounts = [
            address(arb),
            address(router),
            address(manager),
            address(providers[0]),
            address(providers[1]),
            address(providers[2]),
            users[0],
            users[1],
            keepers[0],
            keepers[1],
            owners[0],
            owners[1],
            operator,
            outsider
        ];
    }

    function _assertNoApprovalsOrLock() internal view {
        address[14] memory accounts = _accounts();
        assertEq(uint256(arb.phase()), uint256(Arb.Phase.Idle), "executor remains locked");
        assertEq(manager.locker(), address(0), "V4 remains locked");
        for (uint256 i; i < 4; ++i) {
            for (uint256 j; j < accounts.length; ++j) {
                assertEq(tokens[i].allowance(address(arb), accounts[j]), 0, "residual allowance");
            }
        }
    }
}
