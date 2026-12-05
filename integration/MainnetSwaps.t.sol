// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {FlashLoanArbitrage as Arb} from "../src/FlashLoanArbitrage.sol";
import {IERC20, IV4Manager} from "../src/interfaces/Protocols.sol";
import {MockRouter} from "../test/mocks/MockRouter.sol";

interface IV2Quote {
    function getAmountsOut(uint256 amountIn, address[] calldata path) external view returns (uint256[] memory);
}

interface IV3Quote {
    struct Params {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint24 fee;
        uint160 sqrtPriceLimitX96;
    }
    function quoteExactInputSingle(Params calldata p) external returns (uint256, uint160, uint32, uint256);
}

interface IV4Quote {
    struct Params {
        IV4Manager.PoolKey key;
        bool zeroForOne;
        uint128 exactAmount;
        bytes hookData;
    }
    function quoteExactInputSingle(Params calldata p) external returns (uint256, uint256);
}

contract MainnetSwapsTest is Test {
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address constant V2 = 0x7a250d5630B4cF539739dF2C5dAcb4c659F2488D;
    address constant V3 = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;
    address constant QUOTER3 = 0x61fFE014bA17989E743c5F6cB21bF9697530B21e;
    address constant V4 = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address constant QUOTER4 = 0x52F0E24D1c21C8A0cB1e5a5dD6198556BD9E1203;
    Arb arb;
    MockRouter returningRouter;

    function setUp() public {
        require(block.chainid == 1 && WETH.code.length > 0, "run against mainnet fork");
        arb = new Arb(address(this));
        returningRouter = new MockRouter();
        arb.configureLender(Arb.Lender.Morpho, MORPHO);
        arb.setVenue(Arb.Venue.V2, V2, true);
        arb.setVenue(Arb.Venue.V3, V3, true);
        arb.setVenue(Arb.Venue.V4, V4, true);
        arb.setVenue(Arb.Venue.V2, address(returningRouter), true);
        arb.setRules(WETH, Arb.Rules(address(this), 0.001 ether, 1 ether, 0, 1000 gwei, true));
        arb.setRouteToken(USDC, true);
        arb.setPaused(false);
        deal(WETH, address(returningRouter), 10 ether);
    }

    function trade(Arb.Venue venue, address target, bytes memory data, uint256 quoted)
        internal
        view
        returns (Arb.Trade memory t)
    {
        Arb.Leg[] memory legs = new Arb.Leg[](2);
        legs[0] = Arb.Leg(venue, target, WETH, USDC, quoted, data);
        legs[1] = Arb.Leg(Arb.Venue.V2, address(returningRouter), USDC, WETH, 1.1 ether, bytes(""));
        t = Arb.Trade(
            address(this),
            WETH,
            Arb.Lender.Morpho,
            1 ether,
            0,
            0.001 ether,
            0,
            block.timestamp + 60,
            block.number + 1,
            arb.nonces(address(this)),
            legs
        );
    }

    function run(Arb.Venue venue, address target, bytes memory data, uint256 quote) internal {
        returningRouter.setRate(USDC, WETH, 1.1 ether, quote);
        uint256 lenderBefore = IERC20(WETH).balanceOf(MORPHO);
        assertEq(arb.executeArbitrage(trade(venue, target, data, quote)), 0.09 ether);
        assertEq(IERC20(WETH).balanceOf(MORPHO), lenderBefore);
        assertEq(IERC20(WETH).balanceOf(address(arb)), 0);
        assertEq(IERC20(USDC).balanceOf(address(arb)), 0);
        assertEq(IERC20(WETH).allowance(address(arb), target), 0);
        assertEq(IERC20(WETH).allowance(address(arb), MORPHO), 0);
    }

    function test_mainnetV2SwapWithRealPool() public {
        address[] memory path = new address[](2);
        path[0] = WETH;
        path[1] = USDC;
        uint256[] memory amounts = IV2Quote(V2).getAmountsOut(1 ether, path);
        run(Arb.Venue.V2, V2, bytes(""), amounts[1]);
    }

    function test_mainnetV3SwapWithRealPool() public {
        (uint256 quote,,,) =
            IV3Quote(QUOTER3).quoteExactInputSingle(IV3Quote.Params(WETH, USDC, 1 ether, 500, 0));
        run(Arb.Venue.V3, V3, abi.encode(uint24(500)), quote);
    }

    function test_mainnetV4UnlockSwapAndSettlementWithRealPool() public {
        IV4Manager.PoolKey memory key = IV4Manager.PoolKey(USDC, WETH, 500, 10, address(0));
        (uint256 quote,) =
            IV4Quote(QUOTER4).quoteExactInputSingle(IV4Quote.Params(key, false, 1 ether, bytes("")));
        run(Arb.Venue.V4, V4, abi.encode(key, bytes("")), quote);
    }

    function test_mainnetRealLosingRoundTripRevertsAndRepaymentRollsBack() public {
        Arb.Trade memory t = trade(Arb.Venue.V2, V2, bytes(""), 1);
        t.legs[1].target = V2;
        t.legs[1].minAmountOut = 1;
        uint256 lenderBefore = IERC20(WETH).balanceOf(MORPHO);
        vm.expectRevert(abi.encodeWithSelector(Arb.InsufficientProfit.selector, 0, 0.001 ether));
        arb.executeArbitrage(t);
        assertEq(IERC20(WETH).balanceOf(MORPHO), lenderBefore);
    }
}
