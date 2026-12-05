// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ArbitragePropertyFixture, Arb} from "../helpers/ArbitragePropertyFixture.sol";
import {WalletGas} from "../helpers/WalletGas.sol";

/// @dev TokenOps catches low-level ERC20 call failure and checks optional return data. Exercise
/// both public entry points reaching those calls with the supplied minimum-success-gas helper.
contract FlashLoanArbitrageWalletGasTest is ArbitragePropertyFixture, WalletGas {
    function setUp() public {
        _deployFixture();
        for (uint256 i; i < 4; ++i) {
            tokens[i].mint(address(arb), 123 + i);
        }
    }

    function test_WalletGasMorphoAcrossVenues() public {
        _checkProvider(0);
    }

    function test_WalletGasBalancerAcrossVenues() public {
        _checkProvider(1);
    }

    function test_WalletGasAaveAcrossVenues() public {
        _checkProvider(2);
    }

    function test_WalletGasOptionalReturnAndResetFirstTokens() public {
        for (uint256 i; i < 4; ++i) {
            tokens[i].setBehavior(false, true, true, false);
        }
        for (uint256 kind; kind < 3; ++kind) {
            Arb.Trade memory t = _makeTrade(0, 1e12, 17, kind, 4, 3);
            _price(t, t.amount + 117);
            bytes32 beforeState = _accountingDigest();
            assertSameAtWalletGas(keepers[0], address(arb), abi.encodeCall(arb.executeArbitrage, (t)));
            assertEq(_accountingDigest(), beforeState, "gas helper changed state");
        }
    }

    function test_WalletGasRecoveryStandardAndOptionalReturn() public {
        vm.prank(owners[0]);
        arb.setPaused(true);
        for (uint256 i; i < 2; ++i) {
            tokens[0].setBehavior(false, i == 1, true, false);
            bytes32 beforeState = _accountingDigest();
            assertSameAtWalletGas(
                owners[0], address(arb), abi.encodeCall(arb.recoverToken, (address(tokens[0]), 123))
            );
            assertEq(_accountingDigest(), beforeState, "gas helper changed state");
        }
    }

    function _checkProvider(uint256 kind) private {
        uint256 fee = kind == 0 ? 0 : 7;
        providers[kind].configure(fee, 0);
        // V2/V3 only, followed by V4 first, intermediate, and final legs.
        uint256[4] memory positions = [uint256(2), 0, 2, 3];
        for (uint256 i; i < 4; ++i) {
            uint256 count = i == 0 ? 2 : 4;
            uint256 venueSeed = i == 0 ? 257 : positions[i];
            Arb.Trade memory t = _makeTrade(0, 1e12, 17, kind, count, venueSeed);
            t.maxLoanFee = fee;
            _price(t, t.amount + fee + 117);
            bytes32 beforeState = _accountingDigest();
            assertSameAtWalletGas(keepers[0], address(arb), abi.encodeCall(arb.executeArbitrage, (t)));
            assertEq(_accountingDigest(), beforeState, "gas helper changed state");
        }
    }
}
