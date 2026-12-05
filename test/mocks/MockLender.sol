// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {TokenOps} from "../../src/libraries/TokenOps.sol";

import {IERC20} from "../../src/interfaces/Protocols.sol";

interface ICallbacks {
    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external;
    function executeOperation(
        address asset,
        uint256 amount,
        uint256 premium,
        address initiator,
        bytes calldata data
    ) external returns (bool);
    function receiveFlashLoan(
        address[] calldata tokens,
        uint256[] calldata amounts,
        uint256[] calldata fees,
        bytes calldata data
    ) external;
}

contract MockLender {
    uint256 public fee;
    uint256 public mode;
    uint256 public loans;

    function configure(uint256 fee_, uint256 mode_) external {
        fee = fee_;
        mode = mode_;
    }

    function flashLoan(address token, uint256 amount, bytes calldata data) external {
        _lend(msg.sender, token, amount);
        if (mode == 1) return;
        ICallbacks(msg.sender).onMorphoFlashLoan(mode == 5 ? amount + 1 : amount, _data(data));
        if (mode == 3) ICallbacks(msg.sender).onMorphoFlashLoan(amount, data);
        if (mode != 2) {
            TokenOps.callOptional(
                token, abi.encodeCall(IERC20.transferFrom, (msg.sender, address(this), amount))
            );
        }
        ++loans;
    }

    function flashLoanSimple(address receiver, address token, uint256 amount, bytes calldata data, uint16)
        external
    {
        _lend(receiver, token, amount);
        if (mode == 1) return;
        require(
            ICallbacks(receiver)
                .executeOperation(
                    mode == 6 ? address(this) : token,
                    mode == 5 ? amount + 1 : amount,
                    fee,
                    mode == 7 ? address(this) : msg.sender,
                    _data(data)
                ),
            "callback false"
        );
        if (mode == 3) ICallbacks(receiver).executeOperation(token, amount, fee, msg.sender, data);
        if (mode != 2) {
            TokenOps.callOptional(
                token, abi.encodeCall(IERC20.transferFrom, (receiver, address(this), amount + fee))
            );
        }
        ++loans;
    }

    function flashLoan(
        address receiver,
        address[] calldata tokens,
        uint256[] calldata amounts,
        bytes calldata data
    ) external {
        uint256 beforeBalance = IERC20(tokens[0]).balanceOf(address(this));
        _lend(receiver, tokens[0], amounts[0]);
        if (mode == 1) return;
        uint256[] memory fees = new uint256[](mode == 10 ? 0 : 1);
        if (mode != 10) fees[0] = fee;
        address[] memory callbackTokens = new address[](mode == 11 ? 2 : 1);
        callbackTokens[0] = mode == 6 ? address(this) : tokens[0];
        uint256[] memory callbackAmounts = new uint256[](1);
        callbackAmounts[0] = mode == 5 ? amounts[0] + 1 : amounts[0];
        ICallbacks(receiver).receiveFlashLoan(callbackTokens, callbackAmounts, fees, _data(data));
        if (mode == 3) ICallbacks(receiver).receiveFlashLoan(tokens, amounts, fees, data);
        require(IERC20(tokens[0]).balanceOf(address(this)) == beforeBalance + fee, "not repaid");
        ++loans;
    }

    function _lend(address receiver, address token, uint256 amount) private {
        TokenOps.callOptional(
            token, abi.encodeCall(IERC20.transfer, (receiver, mode == 8 ? amount - 1 : amount))
        );
    }

    function _data(bytes calldata data) private view returns (bytes memory) {
        if (mode == 4) return abi.encodePacked(data, bytes1(0x01));
        return data;
    }
}
