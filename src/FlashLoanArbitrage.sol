// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {
    IERC20,
    IMorpho,
    IAavePool,
    IBalancerVault,
    IV2Router,
    IV3Router,
    IV4Manager
} from "./interfaces/Protocols.sol";
import {TokenOps} from "./libraries/TokenOps.sol";

/// @notice Atomic, noncustodial arbitrage with user-authorized execution and bounded cost reimbursement.
/// @dev Gas/priority fees are paid by the caller in ETH. `cost` reimburses a user-authorized,
/// off-chain estimate in loan-token units. It is not an on-chain oracle measurement of gas.
/// The operator's 10% is taken from gross profit after the lender fee; `cost` is paid out of the
/// user's 90% only, so no caller-declared cost can shrink the operator share.
contract FlashLoanArbitrage {
    using TokenOps for address;

    enum Lender {
        Morpho,
        Balancer,
        Aave
    }
    enum Venue {
        V2,
        V3,
        V4
    }
    enum Phase {
        Idle,
        Preparing,
        AwaitingLoan,
        Swapping,
        AwaitingRepayment,
        Paying
    }

    struct Rules {
        address executor;
        uint256 minNetProfit;
        uint256 maxAmount;
        uint256 maxCost;
        uint256 maxGasPrice;
        bool enabled;
    }

    struct Leg {
        Venue venue;
        address target;
        address tokenIn;
        address tokenOut;
        uint256 minAmountOut;
        bytes data;
    }

    struct Trade {
        address user;
        address loanToken;
        Lender lender;
        uint256 amount;
        uint256 maxLoanFee;
        uint256 minNetProfit;
        uint256 cost;
        uint256 deadline;
        uint256 validUntilBlock;
        uint256 nonce;
        Leg[] legs;
    }

    error Unauthorized();
    error Busy();
    error Paused();
    error InvalidConfiguration();
    error NotConfigured();
    error AlreadyConfigured();
    error InvalidTrade();
    error InvalidRoute();
    error Expired();
    error InvalidNonce();
    error InvalidCallback();
    error LoanNotReceived();
    error LoanNotRepaid();
    error FeeTooHigh();
    error Slippage();
    error PartialSwap();
    error InsufficientProfit(uint256 userProfit, uint256 minimum);

    uint256 public constant OPERATOR_FEE_BPS = 1000;
    uint256 public constant BPS = 10_000;
    uint256 public constant MAX_LEGS = 4;
    uint256 public constant MAX_VALIDITY_BLOCKS = 5;
    uint160 private constant MIN_SQRT_PRICE = 4295128740;
    uint160 private constant MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970341;

    address public owner;
    address public pendingOwner;
    address public operator;
    bool public paused = true;
    /// @notice Set by the first unpause. From then on every configured lender slot is write-once.
    bool public lendersLocked;
    Phase public phase;
    mapping(Lender => address) public lenders;
    mapping(Venue => mapping(address => bool)) public venues;
    mapping(address => bool) public hooks;
    mapping(address => mapping(address => Rules)) public rules;
    mapping(address => mapping(address => bool)) public routeTokens;
    mapping(address => uint256) public nonces;

    bytes32 private activeTrade;
    Lender private activeLender;
    uint256 private startingBalance;
    uint256 private grossProfit;
    uint256 private loanFee;
    bytes32 private v4Request;
    address private v4Manager;

    event OwnershipTransferStarted(address indexed owner, address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event OperatorSet(address indexed operator);
    event PauseSet(bool paused);
    event LenderConfigured(Lender indexed lender, address indexed target);
    event VenueSet(Venue indexed venue, address indexed target, bool enabled);
    event HookSet(address indexed hook, bool enabled);
    event RulesSet(address indexed user, address indexed token, Rules rules);
    event RulesRevoked(address indexed user, address indexed token);
    event RouteTokenSet(address indexed user, address indexed token, bool allowed);
    event NonceInvalidated(address indexed user, uint256 nonce);
    event Recovered(address indexed token, uint256 amount);
    event ArbitrageExecuted(
        address indexed user,
        address indexed token,
        Lender indexed lender,
        uint256 nonce,
        uint256 amount,
        uint256 loanFee,
        uint256 grossProfit,
        uint256 cost,
        uint256 operatorProfit,
        uint256 userProfit
    );

    /// @param initialOwner The launch owner ($owner), never the deploying factory.
    /// @dev No dependencies are called in the constructor. Lenders are configured once after launch.
    constructor(address initialOwner) {
        if (initialOwner == address(0) || initialOwner == address(this)) revert InvalidConfiguration();
        owner = initialOwner;
        operator = initialOwner;
        emit OwnershipTransferred(address(0), initialOwner);
        emit OperatorSet(initialOwner);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    modifier idle() {
        if (phase != Phase.Idle) revert Busy();
        _;
    }

    function transferOwnership(address next) external onlyOwner idle {
        if (next == address(0) || next == address(this)) revert InvalidConfiguration();
        pendingOwner = next;
        emit OwnershipTransferStarted(owner, next);
    }

    function acceptOwnership() external idle {
        if (msg.sender != pendingOwner) revert Unauthorized();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    function setOperator(address next) external onlyOwner idle {
        if (!paused || next == address(0) || next == address(this)) revert InvalidConfiguration();
        operator = next;
        emit OperatorSet(next);
    }

    function setPaused(bool value) external onlyOwner idle {
        if (!value) lendersLocked = true;
        paused = value;
        emit PauseSet(value);
    }

    /// @notice Installation per provider, checked against live code by the owner.
    /// @dev Until the first unpause the owner may replace a slot or clear it with the zero address, so
    /// a mis-pasted address can be corrected before any trade can run. After the first unpause a
    /// configured slot can never change; a slot still empty can be installed once.
    function configureLender(Lender lender, address target) external onlyOwner idle {
        if (!paused) revert InvalidConfiguration();
        if (lendersLocked && lenders[lender] != address(0)) revert AlreadyConfigured();
        if (lendersLocked || target != address(0)) {
            if (target == address(this) || target.code.length == 0) revert InvalidConfiguration();
            for (uint256 i; i < 3; ++i) {
                if (lenders[Lender(i)] == target) revert InvalidConfiguration();
            }
        }
        lenders[lender] = target;
        emit LenderConfigured(lender, target);
    }

    function setVenue(Venue venue, address target, bool enabled) external onlyOwner idle {
        if (!paused || target == address(this) || (enabled && target.code.length == 0)) {
            revert InvalidConfiguration();
        }
        venues[venue][target] = enabled;
        emit VenueSet(venue, target, enabled);
    }

    function setHook(address hook, bool enabled) external onlyOwner idle {
        if (!paused || (enabled && hook.code.length == 0)) revert InvalidConfiguration();
        hooks[hook] = enabled;
        emit HookSet(hook, enabled);
    }

    /// @notice Users approve their relayer, raw-token size/cost ceilings and AFTER-FEE minimum profit.
    function setRules(address token, Rules calldata value) external idle {
        if (
            token.code.length == 0 || value.executor == address(0) || value.executor == address(this)
                || value.minNetProfit == 0 || value.maxAmount == 0 || value.maxGasPrice == 0 || !value.enabled
        ) revert InvalidConfiguration();
        rules[msg.sender][token] = value;
        _invalidate();
        emit RulesSet(msg.sender, token, value);
    }

    function revokeRules(address token) external idle {
        delete rules[msg.sender][token];
        _invalidate();
        emit RulesRevoked(msg.sender, token);
    }

    function setRouteToken(address token, bool allowed) external idle {
        if (allowed && token.code.length == 0) revert InvalidConfiguration();
        routeTokens[msg.sender][token] = allowed;
        _invalidate();
        emit RouteTokenSet(msg.sender, token, allowed);
    }

    function invalidateNonce() external idle {
        _invalidate();
    }

    function _invalidate() private {
        emit NonceInvalidated(msg.sender, ++nonces[msg.sender]);
    }

    /// @notice Only accidental idle balances can be recovered; there are no user deposits.
    function recoverToken(address token, uint256 amount) external onlyOwner idle {
        if (!paused) revert InvalidConfiguration();
        phase = Phase.Paying;
        token.transferExact(owner, amount);
        phase = Phase.Idle;
        emit Recovered(token, amount);
    }

    function executeArbitrage(Trade calldata trade) external idle returns (uint256 userProfit) {
        if (paused) revert Paused();
        phase = Phase.Preparing;
        Rules memory rule = rules[trade.user][trade.loanToken];
        if (!rule.enabled || (msg.sender != trade.user && msg.sender != rule.executor)) {
            revert Unauthorized();
        }
        if (
            trade.user == address(this) || trade.amount == 0 || trade.amount > rule.maxAmount
                || trade.cost > rule.maxCost || tx.gasprice > rule.maxGasPrice
        ) revert InvalidTrade();
        if (trade.deadline < block.timestamp || trade.validUntilBlock < block.number) revert Expired();
        if (trade.validUntilBlock > block.number + MAX_VALIDITY_BLOCKS) revert InvalidTrade();
        if (trade.nonce != nonces[trade.user]) revert InvalidNonce();
        _validateRoute(trade);
        address lender = lenders[trade.lender];
        if (lender.code.length == 0) revert NotConfigured();
        ++nonces[trade.user];
        bytes memory data = abi.encode(trade);
        activeTrade = keccak256(data);
        activeLender = trade.lender;
        startingBalance = IERC20(trade.loanToken).balanceOf(address(this));
        phase = Phase.AwaitingLoan;
        if (trade.lender == Lender.Morpho) {
            IMorpho(lender).flashLoan(trade.loanToken, trade.amount, data);
        } else if (trade.lender == Lender.Balancer) {
            address[] memory tokens = new address[](1);
            uint256[] memory amounts = new uint256[](1);
            tokens[0] = trade.loanToken;
            amounts[0] = trade.amount;
            IBalancerVault(lender).flashLoan(address(this), tokens, amounts, data);
        } else {
            IAavePool(lender).flashLoanSimple(address(this), trade.loanToken, trade.amount, data, 0);
        }
        if (phase != Phase.AwaitingRepayment) revert InvalidCallback();
        phase = Phase.Paying;
        if (IERC20(trade.loanToken).balanceOf(address(this)) != startingBalance + grossProfit) {
            revert LoanNotRepaid();
        }
        if (trade.lender != Lender.Balancer) trade.loanToken.approveExact(lender, 0);

        uint256 minimum = trade.minNetProfit > rule.minNetProfit ? trade.minNetProfit : rule.minNetProfit;
        // The operator share is fixed by measured gross profit alone. The caller-declared reimbursement
        // is charged to the user's share, so whoever declares `cost` cannot reduce the operator's 10%.
        uint256 operatorProfit = grossProfit * OPERATOR_FEE_BPS / BPS;
        uint256 userShare = grossProfit - operatorProfit;
        if (userShare <= trade.cost) revert InsufficientProfit(0, minimum);
        userProfit = userShare - trade.cost;
        if (userProfit < minimum) revert InsufficientProfit(userProfit, minimum);

        trade.loanToken.transferExact(msg.sender, trade.cost);
        trade.loanToken.transferExact(operator, operatorProfit);
        trade.loanToken.transferExact(trade.user, userProfit);
        if (IERC20(trade.loanToken).balanceOf(address(this)) != startingBalance) revert LoanNotRepaid();
        emit ArbitrageExecuted(
            trade.user,
            trade.loanToken,
            trade.lender,
            trade.nonce,
            trade.amount,
            loanFee,
            grossProfit,
            trade.cost,
            operatorProfit,
            userProfit
        );
        delete activeTrade;
        delete startingBalance;
        delete grossProfit;
        delete loanFee;
        phase = Phase.Idle;
    }

    function _validateRoute(Trade calldata trade) private view {
        uint256 count = trade.legs.length;
        if (count < 2 || count > MAX_LEGS) revert InvalidRoute();
        address expected = trade.loanToken;
        for (uint256 i; i < count; ++i) {
            Leg calldata leg = trade.legs[i];
            if (
                leg.tokenIn != expected || leg.tokenIn == leg.tokenOut || leg.minAmountOut == 0
                    || !venues[leg.venue][leg.target] || leg.tokenOut.code.length == 0
            ) revert InvalidRoute();
            if (i + 1 == count) {
                if (leg.tokenOut != trade.loanToken) revert InvalidRoute();
            } else {
                if (!routeTokens[trade.user][leg.tokenOut] || leg.tokenOut == trade.loanToken) {
                    revert InvalidRoute();
                }
                for (uint256 j; j < i; ++j) {
                    if (trade.legs[j].tokenOut == leg.tokenOut) revert InvalidRoute();
                }
            }
            expected = leg.tokenOut;
        }
    }

    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        Trade memory trade = _authenticate(Lender.Morpho, data);
        if (assets != trade.amount) revert InvalidCallback();
        _run(trade, 0);
    }

    function executeOperation(
        address asset,
        uint256 amount,
        uint256 premium,
        address initiator,
        bytes calldata data
    ) external returns (bool) {
        Trade memory trade = _authenticate(Lender.Aave, data);
        if (asset != trade.loanToken || amount != trade.amount || initiator != address(this)) {
            revert InvalidCallback();
        }
        _run(trade, premium);
        return true;
    }

    function receiveFlashLoan(
        address[] calldata tokens,
        uint256[] calldata amounts,
        uint256[] calldata fees,
        bytes calldata data
    ) external {
        Trade memory trade = _authenticate(Lender.Balancer, data);
        if (tokens.length != 1 || amounts.length != 1 || fees.length != 1) revert InvalidCallback();
        if (tokens[0] != trade.loanToken || amounts[0] != trade.amount) revert InvalidCallback();
        _run(trade, fees[0]);
    }

    function _authenticate(Lender kind, bytes calldata data) private returns (Trade memory trade) {
        if (
            phase != Phase.AwaitingLoan || kind != activeLender || msg.sender != lenders[kind]
                || keccak256(data) != activeTrade
        ) revert InvalidCallback();
        phase = Phase.Swapping;
        trade = abi.decode(data, (Trade));
    }

    function _run(Trade memory trade, uint256 fee) private {
        if (fee > trade.maxLoanFee) revert FeeTooHigh();
        if (IERC20(trade.loanToken).balanceOf(address(this)) != startingBalance + trade.amount) {
            revert LoanNotReceived();
        }
        uint256 amount = trade.amount;
        for (uint256 i; i < trade.legs.length; ++i) {
            amount = _swap(trade.legs[i], amount, trade.deadline);
        }
        uint256 repayment = trade.amount + fee;
        if (amount <= repayment) revert InsufficientProfit(0, trade.minNetProfit);
        if (IERC20(trade.loanToken).balanceOf(address(this)) != startingBalance + amount) {
            revert LoanNotRepaid();
        }
        grossProfit = amount - repayment;
        loanFee = fee;
        if (trade.lender == Lender.Balancer) trade.loanToken.transferExact(msg.sender, repayment);
        else trade.loanToken.approveExact(msg.sender, repayment);
        phase = Phase.AwaitingRepayment;
    }

    function _swap(Leg memory leg, uint256 amount, uint256 deadline) private returns (uint256 received) {
        uint256 beforeIn = IERC20(leg.tokenIn).balanceOf(address(this));
        uint256 beforeOut = IERC20(leg.tokenOut).balanceOf(address(this));
        if (leg.venue == Venue.V4) {
            (IV4Manager.PoolKey memory key, bytes memory hookData) =
                abi.decode(leg.data, (IV4Manager.PoolKey, bytes));
            if (
                key.currency0 == address(0) || key.currency0 >= key.currency1 || key.tickSpacing <= 0
                    || (key.hooks != address(0) && !hooks[key.hooks])
                    || amount > uint256(uint128(type(int128).max))
            ) revert InvalidRoute();
            bool zeroForOne = leg.tokenIn == key.currency0;
            if (zeroForOne
                    ? leg.tokenOut != key.currency1
                    : (leg.tokenIn != key.currency1 || leg.tokenOut != key.currency0)) revert InvalidRoute();
            bytes memory request = abi.encode(key, zeroForOne, amount, hookData);
            v4Manager = leg.target;
            v4Request = keccak256(request);
            IV4Manager(leg.target).unlock(request);
            if (v4Request != bytes32(0)) revert InvalidCallback();
            delete v4Manager;
        } else {
            leg.tokenIn.approveExact(leg.target, amount);
            if (leg.venue == Venue.V2) {
                if (leg.data.length != 0) revert InvalidRoute();
                address[] memory path = new address[](2);
                path[0] = leg.tokenIn;
                path[1] = leg.tokenOut;
                IV2Router(leg.target)
                    .swapExactTokensForTokens(amount, leg.minAmountOut, path, address(this), deadline);
            } else {
                uint24 fee = abi.decode(leg.data, (uint24));
                IV3Router(leg.target)
                    .exactInputSingle(
                        IV3Router.ExactInputSingleParams({
                            tokenIn: leg.tokenIn,
                            tokenOut: leg.tokenOut,
                            fee: fee,
                            recipient: address(this),
                            amountIn: amount,
                            amountOutMinimum: leg.minAmountOut,
                            sqrtPriceLimitX96: 0
                        })
                    );
            }
            leg.tokenIn.approveExact(leg.target, 0);
        }
        if (IERC20(leg.tokenIn).balanceOf(address(this)) != beforeIn - amount) revert PartialSwap();
        uint256 afterOut = IERC20(leg.tokenOut).balanceOf(address(this));
        if (afterOut < beforeOut || afterOut - beforeOut < leg.minAmountOut) revert Slippage();
        received = afterOut - beforeOut;
    }

    /// @dev Authenticated one-shot v4 unlock. Hooks cannot re-enter the loan or alter its rules.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (
            phase != Phase.Swapping || msg.sender != v4Manager || v4Request == bytes32(0)
                || keccak256(data) != v4Request
        ) revert InvalidCallback();
        delete v4Request;
        (IV4Manager.PoolKey memory key, bool zeroForOne, uint256 amount, bytes memory hookData) =
            abi.decode(data, (IV4Manager.PoolKey, bool, uint256, bytes));
        int256 delta = IV4Manager(msg.sender)
            .swap(
                key,
                IV4Manager.SwapParams({
                    zeroForOne: zeroForOne,
                    amountSpecified: -int256(amount),
                    sqrtPriceLimitX96: zeroForOne ? MIN_SQRT_PRICE : MAX_SQRT_PRICE
                }),
                hookData
            );
        int128 amount0 = int128(delta >> 128);
        int128 amount1 = int128(delta);
        int256 paid = zeroForOne ? int256(amount0) : int256(amount1);
        int256 got = zeroForOne ? int256(amount1) : int256(amount0);
        if (paid != -int256(amount) || got <= 0) revert PartialSwap();
        address tokenIn = zeroForOne ? key.currency0 : key.currency1;
        address tokenOut = zeroForOne ? key.currency1 : key.currency0;
        IV4Manager(msg.sender).sync(tokenIn);
        tokenIn.transferExact(msg.sender, amount);
        if (IV4Manager(msg.sender).settle() != amount) revert PartialSwap();
        IV4Manager(msg.sender).take(tokenOut, address(this), uint256(got));
        return bytes("");
    }
}
