// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "../../src/interfaces/Protocols.sol";

contract MockERC20 is IERC20 {
    string public symbol;
    uint8 public immutable decimals;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 public totalSupply;
    bool public falseReturn;
    bool public noReturn;
    bool public needsReset;
    bool public taxed;
    bool public rejectZeroApproval;
    address public blockedRecipient;
    address public reentryTarget;
    bytes public reentryData;
    bool public reentrySucceeded;
    bool private calling;

    constructor(string memory symbol_, uint8 decimals_) {
        symbol = symbol_;
        decimals = decimals_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function setBehavior(bool fail, bool noReturn_, bool reset, bool tax) external {
        falseReturn = fail;
        noReturn = noReturn_;
        needsReset = reset;
        taxed = tax;
    }

    function setReentry(address target, bytes memory data) external {
        reentryTarget = target;
        reentryData = data;
    }

    function setRejectZeroApproval(bool value) external {
        rejectZeroApproval = value;
    }

    function setBlockedRecipient(address recipient) external {
        blockedRecipient = recipient;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        if (rejectZeroApproval) require(amount != 0, "zero approval");
        if (needsReset) require(amount == 0 || allowance[msg.sender][spender] == 0, "reset first");
        allowance[msg.sender][spender] = amount;
        return _result();
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return _result();
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        _move(from, to, amount);
        return _result();
    }

    function _move(address from, address to, uint256 amount) private {
        require(to != blockedRecipient, "recipient blocked");
        balanceOf[from] -= amount;
        uint256 fee = taxed && amount > 0 ? 1 : 0;
        balanceOf[to] += amount - fee;
        totalSupply -= fee;
        if (reentryTarget != address(0) && !calling) {
            calling = true;
            (reentrySucceeded,) = reentryTarget.call(reentryData);
            calling = false;
        }
    }

    function _result() private view returns (bool) {
        if (noReturn) {
            assembly ("memory-safe") { return(0, 0) }
        }
        return !falseReturn;
    }
}
