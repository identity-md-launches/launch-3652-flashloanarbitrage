// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {TokenOps} from "../../src/libraries/TokenOps.sol";

import {IERC20, IV3Router} from "../../src/interfaces/Protocols.sol";

contract MockRouter {
    struct Rate {
        uint256 n;
        uint256 d;
    }
    mapping(address => mapping(address => Rate)) public rates;
    bool public spendPartial;
    bool public fail;
    bool public ignoreMinimum;
    address public reentryTarget;
    bytes public reentryData;
    bool public reentrySucceeded;

    function setRate(address from, address to, uint256 n, uint256 d) external {
        rates[from][to] = Rate(n, d);
    }

    function setBehavior(bool partial_, bool fail_, bool ignore) external {
        spendPartial = partial_;
        fail = fail_;
        ignoreMinimum = ignore;
    }

    function setReentry(address target, bytes memory data) external {
        reentryTarget = target;
        reentryData = data;
    }

    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 minimum,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts) {
        require(path.length == 2 && block.timestamp <= deadline, "invalid swap");
        amounts = new uint256[](2);
        amounts[0] = amountIn;
        amounts[1] = _swap(path[0], path[1], amountIn, minimum, to);
    }

    function exactInputSingle(IV3Router.ExactInputSingleParams calldata p)
        external
        payable
        returns (uint256)
    {
        return _swap(p.tokenIn, p.tokenOut, p.amountIn, p.amountOutMinimum, p.recipient);
    }

    function _swap(address from, address to, uint256 amount, uint256 minimum, address receiver)
        private
        returns (uint256 got)
    {
        require(!fail, "venue failed");
        if (reentryTarget != address(0)) (reentrySucceeded,) = reentryTarget.call(reentryData);
        TokenOps.callOptional(
            from,
            abi.encodeCall(
                IERC20.transferFrom, (msg.sender, address(this), spendPartial ? amount - 1 : amount)
            )
        );
        Rate memory rate = rates[from][to];
        got = amount * rate.n / rate.d;
        require(ignoreMinimum || got >= minimum, "slippage");
        TokenOps.callOptional(to, abi.encodeCall(IERC20.transfer, (receiver, got)));
        return type(uint256).max; // Executor must use balances, never a router's reported output.
    }
}
