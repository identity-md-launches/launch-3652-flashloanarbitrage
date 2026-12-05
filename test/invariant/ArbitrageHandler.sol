// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ArbitragePropertyFixture, Arb} from "../helpers/ArbitragePropertyFixture.sol";
import {TokenOps} from "src/libraries/TokenOps.sol";

/// @dev Only this handler is targeted. Mocks cannot randomly mint, change balances or impersonate
/// lenders outside the actions below. Expected balances are a separate ledger, never resynchronised
/// from the executor after an action. Unexpected success/revert is a sticky failure, so Foundry's
/// default handling of reverted handler calls cannot conceal a failed contract call.
contract ArbitrageHandler is ArbitragePropertyFixture {
    mapping(uint256 => mapping(address => uint256)) internal expectedBalance;
    uint256[4] internal expectedSupply;
    uint256[3] internal expectedLoans;
    uint256[2] internal expectedNonce;
    bool[2] internal enabled;
    address[2] internal executors;
    bool[4][2] internal allowed;
    bool[3] internal venueEnabled;
    address internal expectedOwner;
    address internal expectedPending;
    address internal expectedOperator;
    bool internal expectedPaused;
    bytes[2] internal lastTrade;

    string public failure;
    uint256 public successfulTrades;
    uint256 public rejectedTrades;
    uint256 public successfulRecoveries;
    uint256 public donations;

    constructor() {
        _deployFixture();
        expectedOwner = owners[0];
        expectedOperator = operator;
        for (uint256 i; i < 3; ++i) {
            venueEnabled[i] = true;
        }
        for (uint256 i; i < 2; ++i) {
            enabled[i] = true;
            executors[i] = keepers[i];
            expectedNonce[i] = 4;
            for (uint256 j = 1; j < 4; ++j) {
                allowed[i][j] = true;
            }
        }
        address[14] memory accounts = _accounts();
        for (uint256 i; i < 4; ++i) {
            expectedSupply[i] = tokens[i].totalSupply();
            for (uint256 j; j < accounts.length; ++j) {
                expectedBalance[i][accounts[j]] = tokens[i].balanceOf(accounts[j]);
            }
        }
    }

    function trade(uint256 seed, uint96 rawAmount, uint96 rawNet, uint64 cost) external {
        uint256 who = seed % 2;
        uint256 kind = (seed >> 2) % 3;
        // Gross profit is cost + net; the margin keeps the user's share above the declared cost.
        uint256 net = bound(rawNet, _minNet(cost), 1e24);
        uint256 fee = kind == 0 ? 0 : (seed >> 64) % 1e18;
        Arb.Trade memory t =
            _makeTrade(who, bound(rawAmount, 1, 1e24), cost, kind, 2 + (seed >> 4) % 3, seed >> 8);
        t.nonce = expectedNonce[who];
        t.maxLoanFee = fee;
        providers[kind].configure(fee, 0);
        _price(t, t.amount + fee + cost + net);
        address sender = (seed >> 6) % 2 == 0 ? users[who] : executors[who];
        bytes memory error_ = _tradeError(who, t);
        bytes memory result = _invoke(sender, abi.encodeCall(arb.executeArbitrage, (t)), error_);
        if (error_.length == 0) {
            (, uint256 userProfit) = _split(cost + net, cost);
            _check(
                result.length == 32 && keccak256(result) == keccak256(abi.encode(userProfit)),
                "wrong profit return"
            );
            _creditTrade(who, sender, t, fee, net);
        } else {
            ++rejectedTrades;
        }
    }

    function donate(uint256 tokenSeed, uint96 rawAmount) external {
        uint256 index = tokenSeed % 4;
        uint256 amount = bound(rawAmount, 0, 1e24);
        tokens[index].mint(address(arb), amount);
        expectedBalance[index][address(arb)] += amount;
        expectedSupply[index] += amount;
        ++donations;
    }

    function recover(uint256 seed, uint96 rawAmount) external {
        uint256 index = seed % 4;
        uint256 amount = bound(rawAmount, 0, expectedBalance[index][address(arb)] + 1);
        address sender = (seed >> 2) % 3 == 0 ? outsider : expectedOwner;
        bytes memory error_;
        if (sender != expectedOwner) {
            error_ = abi.encodeWithSelector(Arb.Unauthorized.selector);
        } else if (!expectedPaused) {
            error_ = abi.encodeWithSelector(Arb.InvalidConfiguration.selector);
        } else if (amount > expectedBalance[index][address(arb)]) {
            error_ = abi.encodeWithSelector(TokenOps.TokenCallFailed.selector, address(tokens[index]));
        }
        _invoke(sender, abi.encodeCall(arb.recoverToken, (address(tokens[index]), amount)), error_);
        if (error_.length == 0) {
            expectedBalance[index][address(arb)] -= amount;
            expectedBalance[index][expectedOwner] += amount;
            ++successfulRecoveries;
        }
    }

    function pause(bool value) external {
        _pause(value);
    }

    function configureUser(uint256 seed, bool value) external {
        uint256 who = seed % 2;
        uint256 operation = (seed >> 1) % 3;
        if (operation == 0) {
            _invoke(users[who], abi.encodeCall(arb.revokeRules, (address(tokens[0]))), bytes(""));
            enabled[who] = false;
            executors[who] = address(0);
        } else if (operation == 1) {
            address executor = keepers[(seed >> 4) % 2];
            _invoke(
                users[who],
                abi.encodeCall(arb.setRules, (address(tokens[0]), _defaultRules(executor))),
                bytes("")
            );
            enabled[who] = true;
            executors[who] = executor;
        } else {
            uint256 index = 1 + (seed >> 4) % 3;
            _invoke(users[who], abi.encodeCall(arb.setRouteToken, (address(tokens[index]), value)), bytes(""));
            allowed[who][index] = value;
        }
        ++expectedNonce[who];
    }

    function invalidate(uint256 seed) external {
        uint256 who = seed % 2;
        _invoke(users[who], abi.encodeCall(arb.invalidateNonce, ()), bytes(""));
        ++expectedNonce[who];
    }

    function proposeOwner(uint256 seed) external {
        address next = owners[seed % 2];
        _invoke(expectedOwner, abi.encodeCall(arb.transferOwnership, (next)), bytes(""));
        expectedPending = next;
    }

    function acceptOwner(uint256 seed) external {
        address sender = seed % 3 == 2 ? outsider : owners[seed % 3];
        bool authorized = sender == expectedPending;
        _invoke(
            sender,
            abi.encodeCall(arb.acceptOwnership, ()),
            authorized ? bytes("") : abi.encodeWithSelector(Arb.Unauthorized.selector)
        );
        if (authorized) {
            expectedOwner = sender;
            expectedPending = address(0);
        }
    }

    function changeOperator(uint256 seed) external {
        address[14] memory accounts = _accounts();
        address next = accounts[6 + seed % 7];
        _invoke(
            expectedOwner,
            abi.encodeCall(arb.setOperator, (next)),
            expectedPaused ? bytes("") : abi.encodeWithSelector(Arb.InvalidConfiguration.selector)
        );
        if (expectedPaused) expectedOperator = next;
    }

    function changeVenue(uint256 seed, bool value) external {
        uint256 kind = seed % 3;
        address target = kind == 2 ? address(manager) : address(router);
        _invoke(
            expectedOwner,
            abi.encodeCall(arb.setVenue, (Arb.Venue(kind), target, value)),
            expectedPaused ? bytes("") : abi.encodeWithSelector(Arb.InvalidConfiguration.selector)
        );
        if (expectedPaused) venueEnabled[kind] = value;
    }

    function unauthorizedAdministration(uint256 seed) external {
        bytes memory call_;
        uint256 operation = seed % 7;
        if (operation == 0) call_ = abi.encodeCall(arb.setPaused, (true));
        if (operation == 1) call_ = abi.encodeCall(arb.setOperator, (outsider));
        if (operation == 2) call_ = abi.encodeCall(arb.transferOwnership, (outsider));
        if (operation == 3) {
            call_ = abi.encodeCall(arb.configureLender, (Arb.Lender.Morpho, address(router)));
        }
        if (operation == 4) call_ = abi.encodeCall(arb.setVenue, (Arb.Venue.V2, address(router), false));
        if (operation == 5) call_ = abi.encodeCall(arb.setHook, (address(router), true));
        if (operation == 6) call_ = abi.encodeCall(arb.recoverToken, (address(tokens[0]), 1));
        _invoke(outsider, call_, abi.encodeWithSelector(Arb.Unauthorized.selector));
    }

    /// @dev The fixture has unpaused once, so every installed lender slot is permanent: the owner
    /// cannot replace, swap or clear one, paused or not.
    function lockedLenderChange(uint256 seed) external {
        uint256 slot = seed % 3;
        uint256 choice = (seed >> 2) % 4;
        address target = choice == 0
            ? address(0)
            : choice == 1
                ? address(router)
                : choice == 2 ? address(manager) : address(providers[(slot + 1) % 3]);
        bytes memory error_ = expectedPaused
            ? abi.encodeWithSelector(Arb.AlreadyConfigured.selector)
            : abi.encodeWithSelector(Arb.InvalidConfiguration.selector);
        _invoke(expectedOwner, abi.encodeCall(arb.configureLender, (Arb.Lender(slot), target)), error_);
    }

    function staleTrade(uint256 seed) external {
        uint256 who = seed % 2;
        bytes memory call_ = lastTrade[who];
        if (call_.length == 0) {
            Arb.Trade memory t = _makeTrade(who, 1, 0, 0, 2, 2);
            t.nonce = expectedNonce[who] + 1;
            call_ = abi.encodeCall(arb.executeArbitrage, (t));
        }
        bytes4 error_ = expectedPaused
            ? Arb.Paused.selector
            : !enabled[who] ? Arb.Unauthorized.selector : Arb.InvalidNonce.selector;
        _invoke(users[who], call_, abi.encodeWithSelector(error_));
        ++rejectedTrades;
    }

    function unsolicitedCallback(uint256 seed, bytes32 data) external {
        uint256 kind = seed % 4;
        bytes memory call_;
        if (kind == 0) call_ = abi.encodeCall(arb.onMorphoFlashLoan, (uint256(data), abi.encode(data)));
        if (kind == 1) {
            call_ = abi.encodeCall(
                arb.receiveFlashLoan, (new address[](0), new uint256[](0), new uint256[](0), abi.encode(data))
            );
        }
        if (kind == 2) {
            call_ = abi.encodeCall(
                arb.executeOperation, (address(tokens[0]), uint256(data), 0, address(arb), abi.encode(data))
            );
        }
        if (kind == 3) call_ = abi.encodeCall(arb.unlockCallback, (abi.encode(data)));
        address sender =
            (seed >> 2) % 2 == 0 ? outsider : kind == 3 ? address(manager) : address(providers[kind]);
        _invoke(sender, call_, abi.encodeWithSelector(Arb.InvalidCallback.selector));
    }

    /// @dev Restore legitimate authorization before injecting a single deep failure. This action
    /// exercises the lender/swap/payout paths even after long sequences of revocation or pausing.
    function rejectedTrade(uint256 seed, uint96 rawAmount) external {
        uint256 who = seed % 2;
        _ready(who);
        uint256 kind = (seed >> 2) % 3;
        uint256 mutation = (seed >> 4) % 12;
        if (mutation == 4) kind = 1;
        Arb.Trade memory t = _makeTrade(who, bound(rawAmount, 2, 1e24), 7, kind, 4, (seed >> 8) % 4);
        t.nonce = expectedNonce[who];
        _price(t, t.amount + 107);
        providers[kind].configure(0, 0);
        address sender = users[who];
        bytes memory error_;
        if (mutation == 0) {
            sender = outsider;
            error_ = abi.encodeWithSelector(Arb.Unauthorized.selector);
        }
        if (mutation == 1) {
            ++t.nonce;
            error_ = abi.encodeWithSelector(Arb.InvalidNonce.selector);
        }
        if (mutation == 2) {
            t.minNetProfit = 91;
            error_ = abi.encodeWithSelector(Arb.InsufficientProfit.selector, 90, 91);
        }
        if (mutation == 3) {
            providers[kind].configure(0, kind == 1 ? 3 : 2);
            error_ =
                abi.encodeWithSelector(kind == 1 ? Arb.InvalidCallback.selector : Arb.LoanNotRepaid.selector);
        }
        if (mutation == 4) {
            providers[kind].configure(1, 0);
            error_ = abi.encodeWithSelector(Arb.FeeTooHigh.selector);
        }
        if (mutation == 5) {
            router.setBehavior(true, false, false);
            error_ = abi.encodeWithSelector(Arb.PartialSwap.selector);
        }
        if (mutation == 6) {
            tokens[0].setBlockedRecipient(users[who]);
            error_ = abi.encodeWithSelector(TokenOps.TokenCallFailed.selector, address(tokens[0]));
        }
        if (mutation == 7) {
            t.legs[3].minAmountOut = t.amount + 108;
            router.setBehavior(false, false, true);
            error_ = abi.encodeWithSelector(Arb.Slippage.selector);
        }
        if (mutation == 8) {
            providers[kind].configure(0, 4);
            error_ = abi.encodeWithSelector(Arb.InvalidCallback.selector);
        }
        if (mutation == 9) {
            providers[kind].configure(0, 8);
            error_ = abi.encodeWithSelector(Arb.LoanNotReceived.selector);
        }
        if (mutation == 10) {
            t.legs[2].tokenOut = address(tokens[1]);
            error_ = abi.encodeWithSelector(Arb.InvalidRoute.selector);
        }
        if (mutation == 11) {
            uint256 position = (seed >> 8) % 4;
            manager.configure(position == 3 ? t.amount + 107 : t.amount, t.amount, 5);
            error_ = abi.encodeWithSelector(Arb.PartialSwap.selector);
        }
        _invoke(sender, abi.encodeCall(arb.executeArbitrage, (t)), error_);
        ++rejectedTrades;
        providers[kind].configure(0, 0);
        router.setBehavior(false, false, false);
        manager.configure(1, 1, 0);
        tokens[0].setBlockedRecipient(address(0));
    }

    function reentrantTrade(uint256 seed, uint96 rawAmount) external {
        uint256 who = seed % 2;
        _ready(who);
        uint256 kind = (seed >> 2) % 3;
        providers[kind].configure(0, 0);
        Arb.Trade memory t = _makeTrade(who, bound(rawAmount, 1, 1e24), 1, kind, 4, seed >> 4);
        t.nonce = expectedNonce[who];
        _price(t, t.amount + 101);
        router.setReentry(address(arb), abi.encodeCall(arb.invalidateNonce, ()));
        tokens[0].setReentry(address(arb), abi.encodeCall(arb.setRouteToken, (address(tokens[1]), true)));
        _invoke(users[who], abi.encodeCall(arb.executeArbitrage, (t)), bytes(""));
        _check(!router.reentrySucceeded() && !tokens[0].reentrySucceeded(), "external dependency reentered");
        _creditTrade(who, users[who], t, 0, 100);
        router.setReentry(address(0), bytes(""));
        tokens[0].setReentry(address(0), bytes(""));
    }

    function _pause(bool value) private {
        _invoke(expectedOwner, abi.encodeCall(arb.setPaused, (value)), bytes(""));
        expectedPaused = value;
    }

    function _ready(uint256 who) private {
        if (!enabled[who]) {
            _invoke(
                users[who],
                abi.encodeCall(arb.setRules, (address(tokens[0]), _defaultRules(keepers[who]))),
                bytes("")
            );
            executors[who] = keepers[who];
            enabled[who] = true;
            ++expectedNonce[who];
        }
        for (uint256 i = 1; i < 4; ++i) {
            if (!allowed[who][i]) {
                _invoke(users[who], abi.encodeCall(arb.setRouteToken, (address(tokens[i]), true)), bytes(""));
                allowed[who][i] = true;
                ++expectedNonce[who];
            }
        }
        for (uint256 i; i < 3; ++i) {
            if (!venueEnabled[i]) {
                if (!expectedPaused) _pause(true);
                _invoke(
                    expectedOwner,
                    abi.encodeCall(
                        arb.setVenue, (Arb.Venue(i), i == 2 ? address(manager) : address(router), true)
                    ),
                    bytes("")
                );
                venueEnabled[i] = true;
            }
        }
        if (expectedPaused) _pause(false);
    }

    function _tradeError(uint256 who, Arb.Trade memory t) private view returns (bytes memory) {
        if (expectedPaused) return abi.encodeWithSelector(Arb.Paused.selector);
        if (!enabled[who]) return abi.encodeWithSelector(Arb.Unauthorized.selector);
        for (uint256 i; i < t.legs.length; ++i) {
            if (!venueEnabled[uint256(t.legs[i].venue)] || (i + 1 < t.legs.length && !allowed[who][i + 1])) {
                return abi.encodeWithSelector(Arb.InvalidRoute.selector);
            }
        }
        return bytes("");
    }

    function _creditTrade(uint256 who, address sender, Arb.Trade memory t, uint256 fee, uint256 net) private {
        // Principal returns to the lender; fees and all payouts come from the venue balances.
        expectedBalance[0][address(providers[uint256(t.lender)])] += fee;
        for (uint256 i; i < t.legs.length; ++i) {
            uint256 next = i + 1 == t.legs.length ? 0 : i + 1;
            uint256 output = next == 0 ? t.amount + fee + t.cost + net : t.amount;
            expectedBalance[i][t.legs[i].target] += t.amount;
            expectedBalance[next][t.legs[i].target] -= output;
        }
        (uint256 operatorShare, uint256 userProfit) = _split(t.cost + net, t.cost);
        expectedBalance[0][sender] += t.cost;
        expectedBalance[0][expectedOperator] += operatorShare;
        expectedBalance[0][users[who]] += userProfit;
        ++expectedNonce[who];
        ++expectedLoans[uint256(t.lender)];
        ++successfulTrades;
        lastTrade[who] = abi.encodeCall(arb.executeArbitrage, (t));
    }

    function _invoke(address sender, bytes memory data, bytes memory error_)
        private
        returns (bytes memory result)
    {
        vm.prank(sender);
        (bool ok, bytes memory returned) = address(arb).call(data);
        if (error_.length == 0) {
            _check(ok, "unexpected revert");
        } else {
            _check(!ok, "expected rejection succeeded");
            _check(keccak256(returned) == keccak256(error_), "wrong rejection reason");
        }
        return returned;
    }

    function _check(bool condition, string memory reason) private {
        if (!condition && bytes(failure).length == 0) failure = reason;
    }

    /// @dev Called from the invariant, not selected as a fuzz action.
    function assertModel() external view {
        assertEq(failure, "", "unexpected result in a handler action");
        _assertNoApprovalsOrLock();
        assertEq(arb.owner(), expectedOwner);
        assertEq(arb.pendingOwner(), expectedPending);
        assertEq(arb.operator(), expectedOperator);
        assertEq(arb.paused(), expectedPaused);
        address[14] memory accounts = _accounts();
        for (uint256 i; i < 4; ++i) {
            uint256 sum;
            for (uint256 j; j < accounts.length; ++j) {
                uint256 actual = tokens[i].balanceOf(accounts[j]);
                assertEq(actual, expectedBalance[i][accounts[j]], "balance differs from independent ledger");
                sum += actual;
            }
            assertEq(sum, expectedSupply[i], "tokens escaped the tracked participants");
            assertEq(tokens[i].totalSupply(), expectedSupply[i], "supply changed outside donation action");
        }
        assertTrue(arb.lendersLocked(), "lender lock reopened");
        for (uint256 i; i < 3; ++i) {
            assertEq(arb.lenders(Arb.Lender(i)), address(providers[i]), "lender changed");
            assertEq(providers[i].loans(), expectedLoans[i], "loan survived rejected trade");
            assertEq(arb.venues(Arb.Venue(i), i == 2 ? address(manager) : address(router)), venueEnabled[i]);
        }
        assertFalse(arb.hooks(address(router)), "unauthorized hook enabled");
        assertEq(arb.nonces(address(router)), 0, "router changed nonce during reentry");
        assertEq(arb.nonces(address(tokens[0])), 0, "token changed nonce during reentry");
        for (uint256 i; i < 2; ++i) {
            assertEq(arb.nonces(users[i]), expectedNonce[i], "nonce diverged");
            (address executor, uint256 minimum, uint256 amount, uint256 cost, uint256 gasPrice, bool active) =
                arb.rules(users[i], address(tokens[0]));
            assertEq(active, enabled[i]);
            assertEq(executor, executors[i]);
            assertEq(minimum, enabled[i] ? 1 : 0);
            assertEq(amount, enabled[i] ? type(uint128).max : 0);
            assertEq(cost, enabled[i] ? type(uint128).max : 0);
            assertEq(gasPrice, enabled[i] ? 100 gwei : 0);
            for (uint256 j = 1; j < 4; ++j) {
                assertEq(arb.routeTokens(users[i], address(tokens[j])), allowed[i][j]);
            }
        }
    }
}
