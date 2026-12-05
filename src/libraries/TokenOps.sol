// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "../interfaces/Protocols.sol";

/// @notice Optional-return ERC20 operations. No persistent or unlimited allowances.
library TokenOps {
    error TokenCallFailed(address token);
    error UnexpectedBalance(address token);

    function callOptional(address token, bytes memory data) internal {
        if (token.code.length == 0) revert TokenCallFailed(token);
        (bool ok, bytes memory result) = token.call(data);
        if (!ok || (result.length != 0 && (result.length != 32 || !abi.decode(result, (bool))))) {
            revert TokenCallFailed(token);
        }
    }

    function approveExact(address token, address spender, uint256 amount) internal {
        // Reset first for USDT-style approvals, but only when an allowance is actually left: tokens
        // such as mainnet BNB reject approve(spender, 0), and a zero allowance needs no reset.
        if (IERC20(token).allowance(address(this), spender) != 0) {
            callOptional(token, abi.encodeCall(IERC20.approve, (spender, 0)));
        }
        if (amount != 0) callOptional(token, abi.encodeCall(IERC20.approve, (spender, amount)));
    }

    function transferExact(address token, address recipient, uint256 amount) internal {
        if (amount == 0) return;
        uint256 beforeSelf = IERC20(token).balanceOf(address(this));
        uint256 beforeRecipient = IERC20(token).balanceOf(recipient);
        callOptional(token, abi.encodeCall(IERC20.transfer, (recipient, amount)));
        if (
            IERC20(token).balanceOf(address(this)) != beforeSelf - amount
                || IERC20(token).balanceOf(recipient) != beforeRecipient + amount
        ) revert UnexpectedBalance(token);
    }
}
