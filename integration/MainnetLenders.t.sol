// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {Test} from "forge-std/Test.sol";
import {FlashLoanArbitrage as Arb} from "../src/FlashLoanArbitrage.sol";
import {IERC20} from "../src/interfaces/Protocols.sol";
import {MockERC20} from "../test/mocks/MockERC20.sol";
import {MockRouter} from "../test/mocks/MockRouter.sol";

contract MainnetLendersTest is Test {
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address constant BALANCER = 0xBA12222222228d8Ba445958a75a0704d566BF2C8;
    address constant AAVE = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    Arb arb;
    MockERC20 token;
    MockRouter router;

    function setUp() public {
        require(block.chainid == 1 && WETH.code.length > 0, "run against mainnet fork");
        arb = new Arb(address(this));
        token = new MockERC20("MOCK", 18);
        router = new MockRouter();
        arb.configureLender(Arb.Lender.Morpho, MORPHO);
        arb.configureLender(Arb.Lender.Balancer, BALANCER);
        arb.configureLender(Arb.Lender.Aave, AAVE);
        arb.setVenue(Arb.Venue.V2, address(router), true);
        arb.setRules(WETH, Arb.Rules(address(this), 0.001 ether, 1 ether, 0.01 ether, 1000 gwei, true));
        arb.setRouteToken(address(token), true);
        arb.setPaused(false);
        deal(WETH, address(router), 10 ether);
        token.mint(address(router), 10 ether);
        router.setRate(WETH, address(token), 1, 1);
        router.setRate(address(token), WETH, 11, 10);
    }

    function go(Arb.Lender lender) internal {
        Arb.Leg[] memory legs = new Arb.Leg[](2);
        legs[0] = Arb.Leg(Arb.Venue.V2, address(router), WETH, address(token), 1, bytes(""));
        legs[1] = Arb.Leg(Arb.Venue.V2, address(router), address(token), WETH, 1, bytes(""));
        Arb.Trade memory trade = Arb.Trade(
            address(this),
            WETH,
            lender,
            1 ether,
            0.001 ether,
            0.001 ether,
            0,
            block.timestamp + 60,
            block.number + 1,
            arb.nonces(address(this)),
            legs
        );
        uint256 beforeLender = IERC20(WETH).balanceOf(arb.lenders(lender));
        uint256 beforeUser = IERC20(WETH).balanceOf(address(this));
        assertGt(arb.executeArbitrage(trade), 0);
        assertEq(IERC20(WETH).balanceOf(address(arb)), 0);
        assertEq(IERC20(WETH).allowance(address(arb), arb.lenders(lender)), 0);
        assertGt(IERC20(WETH).balanceOf(address(this)), beforeUser);
        assertGe(IERC20(WETH).balanceOf(arb.lenders(lender)), beforeLender);
    }

    function test_mainnetMorphoActualLoanAndRepayment() public {
        go(Arb.Lender.Morpho);
    }

    function test_mainnetBalancerActualLoanAndRepayment() public {
        go(Arb.Lender.Balancer);
    }

    function test_mainnetAaveActualLoanAndRepayment() public {
        go(Arb.Lender.Aave);
    }
}
