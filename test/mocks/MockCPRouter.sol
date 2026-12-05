// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "../../src/interfaces/Protocols.sol";
import {TokenOps} from "../../src/libraries/TokenOps.sol";

/// @dev Pair + factory + router fixture for the Node/Anvil end-to-end check.
contract MockCPRouter {
    address public immutable token0;
    address public immutable token1;
    uint112 private reserve0;
    uint112 private reserve1;

    constructor(address a, address b) {
        (token0, token1) = a < b ? (a, b) : (b, a);
    }

    function factory() external view returns (address) {
        return address(this);
    }

    function getPair(address a, address b) external view returns (address) {
        require((a == token0 && b == token1) || (a == token1 && b == token0), "wrong pair");
        return address(this);
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        return (reserve0, reserve1, uint32(block.timestamp));
    }

    function sync() public {
        reserve0 = uint112(IERC20(token0).balanceOf(address(this)));
        reserve1 = uint112(IERC20(token1).balanceOf(address(this)));
    }

    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 minimum,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts) {
        require(path.length == 2 && block.timestamp <= deadline, "bad route");
        bool forward = path[0] == token0;
        require(forward ? path[1] == token1 : (path[0] == token1 && path[1] == token0), "bad tokens");
        (uint256 ri, uint256 ro) = forward ? (reserve0, reserve1) : (reserve1, reserve0);
        uint256 withFee = amountIn * 9970;
        uint256 out = withFee * ro / (ri * 10000 + withFee);
        require(out >= minimum, "slippage");
        TokenOps.callOptional(
            path[0], abi.encodeCall(IERC20.transferFrom, (msg.sender, address(this), amountIn))
        );
        TokenOps.callOptional(path[1], abi.encodeCall(IERC20.transfer, (to, out)));
        sync();
        amounts = new uint256[](2);
        amounts[0] = amountIn;
        amounts[1] = out;
    }
}
