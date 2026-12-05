// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {TokenOps} from "../../src/libraries/TokenOps.sol";

import {IERC20, IV4Manager} from "../../src/interfaces/Protocols.sol";

interface IUnlock {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}

contract MockV4Manager is IV4Manager {
    address public locker;
    uint256 public mode;
    uint256 public numerator = 1;
    uint256 public denominator = 1;
    address private synced;
    uint256 private snapshot;
    uint256 private debt;
    uint256 private credit;

    function configure(uint256 n, uint256 d, uint256 mode_) external {
        numerator = n;
        denominator = d;
        mode = mode_;
    }

    function unlock(bytes calldata data) external returns (bytes memory result) {
        require(locker == address(0), "locked");
        if (mode == 1) return bytes("");
        locker = msg.sender;
        result = IUnlock(msg.sender).unlockCallback(mode == 2 ? abi.encodePacked(data, bytes1(0x01)) : data);
        if (mode == 3) IUnlock(msg.sender).unlockCallback(data);
        require(debt == 0 && credit == 0, "unsettled");
        locker = address(0);
    }

    function swap(PoolKey calldata, SwapParams calldata p, bytes calldata) external returns (int256) {
        require(msg.sender == locker && p.amountSpecified < 0, "invalid swap");
        uint256 amount = uint256(-p.amountSpecified);
        debt = mode == 4 ? amount - 1 : amount;
        credit = amount * numerator / denominator;
        int128 a0 = p.zeroForOne ? -int128(int256(debt)) : int128(int256(credit));
        int128 a1 = p.zeroForOne ? int128(int256(credit)) : -int128(int256(debt));
        return (int256(a0) << 128) | int256(uint256(uint128(a1)));
    }

    function sync(address currency) external {
        require(msg.sender == locker);
        synced = currency;
        snapshot = IERC20(currency).balanceOf(address(this));
    }

    function settle() external payable returns (uint256 paid) {
        require(msg.sender == locker);
        paid = IERC20(synced).balanceOf(address(this)) - snapshot;
        require(paid == debt, "bad payment");
        debt = 0;
        if (mode == 5) return paid - 1;
    }

    function take(address currency, address to, uint256 amount) external {
        require(msg.sender == locker && amount == credit);
        credit = 0;
        TokenOps.callOptional(currency, abi.encodeCall(IERC20.transfer, (to, amount)));
    }
}
