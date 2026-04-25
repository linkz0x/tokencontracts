// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface IDividendToken {
    function distributeDividends() external payable;
    function effectiveSupply() external view returns (uint256);
}

/// @title LotteryHook
/// @notice Fomo3D-style last-buyer lottery with ETH dividends for an ETH-paired Uniswap V4 pool.
/// @dev User pays 5% total on buys and sells: 0.7% protocol, 3.0% jackpot, 1.0% dividends, 0.3% LP.
///      Launch phase (first 10 min) elevates the hook fee to 30%→20%→10%, extra going to jackpot.
contract LotteryHook is BaseHook, Ownable, ReentrancyGuard {
    using PoolIdLibrary for PoolKey;

    // ───────────────────────────────────────────────────────────────
    // Immutables
    // ───────────────────────────────────────────────────────────────
    address public immutable gameToken;

    // ───────────────────────────────────────────────────────────────
    // Launch state
    // ───────────────────────────────────────────────────────────────
    uint256 public launchTimestamp;
    bool public gameStarted;

    // ───────────────────────────────────────────────────────────────
    // Game state
    // ───────────────────────────────────────────────────────────────
    uint256 public currentRound;
    address public lastBuyer;
    uint256 public roundEndsAt;
    uint256 public jackpot;
    uint256 public accumulatedProtocolFees;
    mapping(address => uint256) public lastBuyBlock;

    // ───────────────────────────────────────────────────────────────
    // Configurable
    // ───────────────────────────────────────────────────────────────
    uint256 public minQualifyingBuy = 0.008 ether;
    address public feeRecipient;
    bool public paused;

    // ───────────────────────────────────────────────────────────────
    // Lifetime stats
    // ───────────────────────────────────────────────────────────────
    uint256 public totalJackpotsPaid;
    uint256 public totalDividendsRouted;
    uint256 public totalProtocolFeesEarned;
    uint256 public totalDividendsRedirected;

    // ───────────────────────────────────────────────────────────────
    // Constants
    // ───────────────────────────────────────────────────────────────
    uint256 public constant LAUNCH_DURATION   = 10 minutes;
    uint256 public constant INITIAL_TIMER     = 30 minutes;
    uint256 public constant MAX_TIMER         = 2 hours;
    uint256 public constant COOLDOWN_BLOCKS   = 3;
    uint256 public constant WINNER_SHARE_BPS  = 8000;
    uint256 public constant SEED_SHARE_BPS    = 2000;
    uint256 public constant EXTENSION_COEF    = 2500;
    uint256 public constant EXTENSION_CAP_BPS = 200;
    uint256 public constant FAILED_PAYOUT_GAS = 30_000;
    uint256 public constant MIN_BUY_FLOOR     = 0.001 ether;
    uint256 public constant MIN_BUY_CEILING   = 0.1 ether;

    uint256 public constant PROTOCOL_BPS_OF_SWAP = 70;
    uint256 public constant DIVIDEND_BPS_OF_SWAP = 100;

    // ───────────────────────────────────────────────────────────────
    // Events
    // ───────────────────────────────────────────────────────────────
    event GameStarted(uint256 indexed round, uint256 endsAt, uint256 initialJackpot);
    event BuyQualified(address indexed buyer, uint256 ethAmount, uint256 newEndsAt, uint256 jackpot, uint256 round);
    event WinnerPaid(uint256 indexed round, address indexed winner, uint256 amount);
    event PayoutFailedRedirected(uint256 indexed round, address indexed originalWinner, uint256 amount, address redirectedTo);
    event FeesCollected(uint256 protocolPortion, uint256 jackpotPortion, uint256 dividendPortion);
    event DividendsRedirectedToJackpot(uint256 amount);
    event ProtocolFeesWithdrawn(address indexed recipient, uint256 amount);
    event MinBuyUpdated(uint256 newMin);
    event FeeRecipientUpdated(address indexed newRecipient);
    event EmergencyPaused();
    event EmergencyUnpaused();

    // ───────────────────────────────────────────────────────────────
    // Errors
    // ───────────────────────────────────────────────────────────────
    error GamePausedErr();
    error NotFeeRecipient();
    error CannotRescueGameToken();
    error CannotRescueEthThisWay();
    error MinBuyOutOfRange();
    error ZeroAddress();
    error RoundStillActive();
    error PoolMustBeEthPaired();
    error FeeTooLarge();

    // ───────────────────────────────────────────────────────────────
    // Constructor
    // ───────────────────────────────────────────────────────────────
    constructor(
        IPoolManager _poolManager,
        address _gameToken,
        address _feeRecipient,
        address _owner
    ) BaseHook(_poolManager) Ownable(_owner) {
        if (_gameToken == address(0)) revert ZeroAddress();
        if (_feeRecipient == address(0)) revert ZeroAddress();
        if (_owner == address(0)) revert ZeroAddress();
        gameToken = _gameToken;
        feeRecipient = _feeRecipient;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize:         true,
            afterInitialize:          false,
            beforeAddLiquidity:       false,
            afterAddLiquidity:        false,
            beforeRemoveLiquidity:    false,
            afterRemoveLiquidity:     false,
            beforeSwap:               true,
            afterSwap:                true,
            beforeDonate:             false,
            afterDonate:              false,
            beforeSwapReturnDelta:    true,
            afterSwapReturnDelta:     true,
            afterAddLiquidityReturnDelta:    false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ───────────────────────────────────────────────────────────────
    // Hook callbacks
    // ───────────────────────────────────────────────────────────────

    function _beforeInitialize(address, PoolKey calldata key, uint160)
        internal
        override
        returns (bytes4)
    {
        // ETH (address(0)) is always currency0 due to sort ordering; enforce pairing.
        if (Currency.unwrap(key.currency0) != address(0)) revert PoolMustBeEthPaired();
        if (launchTimestamp == 0) {
            launchTimestamp = block.timestamp;
        }
        return BaseHook.beforeInitialize.selector;
    }

    /// @dev Takes the fee on the ETH side when ETH is the specified currency
    ///      (buy+exactIn, sell+exactOut). Returns +feeAmount as specifiedDelta.
    function _beforeSwap(
        address /* sender */,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata /* hookData */
    ) internal override returns (bytes4, BeforeSwapDelta, uint24) {
        if (paused) revert GamePausedErr();

        bool exactIn = params.amountSpecified < 0;
        bool ethIsSpecified = (exactIn == params.zeroForOne);

        if (!ethIsSpecified) {
            return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        uint256 ethAmount = exactIn
            ? uint256(-params.amountSpecified)
            : uint256(params.amountSpecified);

        bool isBuy = params.zeroForOne;
        uint256 feeBps = _getCurrentFeeBps(isBuy);
        uint256 feeAmount = (ethAmount * feeBps) / 10_000;

        if (feeAmount == 0) {
            return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }
        if (feeAmount > uint256(uint128(type(int128).max))) revert FeeTooLarge();

        _takeAndAccount(key.currency0, ethAmount, feeAmount);

        return (
            BaseHook.beforeSwap.selector,
            toBeforeSwapDelta(int128(uint128(feeAmount)), int128(0)),
            0
        );
    }

    /// @dev Takes the fee on the ETH side when ETH is the unspecified currency
    ///      (sell+exactIn, buy+exactOut). Also handles round settlement, round
    ///      start, and qualifying-buy timer extension.
    function _afterSwap(
        address /* sender */,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata /* hookData */
    ) internal override returns (bytes4, int128) {
        if (paused) revert GamePausedErr();

        if (gameStarted && lastBuyer != address(0) && block.timestamp > roundEndsAt) {
            _settleRound();
        }

        if (!gameStarted && block.timestamp >= launchTimestamp + LAUNCH_DURATION) {
            _startFirstRound();
        }

        bool exactIn = params.amountSpecified < 0;
        bool isBuy = params.zeroForOne;
        bool ethIsSpecified = (exactIn == isBuy);

        uint256 ethFeeTaken;
        if (!ethIsSpecified) {
            ethFeeTaken = _afterSwapCollectEthFee(key.currency0, delta, isBuy);
        }

        if (isBuy && gameStarted && exactIn) {
            _processQualifyingBuy(uint256(-params.amountSpecified));
        }

        return (BaseHook.afterSwap.selector, int128(uint128(ethFeeTaken)));
    }

    function _afterSwapCollectEthFee(
        Currency ethCurrency,
        BalanceDelta delta,
        bool isBuy
    ) internal returns (uint256) {
        int128 eth0 = delta.amount0();
        uint256 ethAmount = eth0 >= 0 ? uint256(uint128(eth0)) : uint256(uint128(-eth0));

        uint256 feeBps = _getCurrentFeeBps(isBuy);
        uint256 feeAmount = (ethAmount * feeBps) / 10_000;

        if (feeAmount == 0) return 0;
        if (feeAmount > uint256(uint128(type(int128).max))) revert FeeTooLarge();

        _takeAndAccount(ethCurrency, ethAmount, feeAmount);
        return feeAmount;
    }

    function _takeAndAccount(
        Currency ethCurrency,
        uint256 ethAmount,
        uint256 feeAmount
    ) internal {
        poolManager.take(ethCurrency, address(this), feeAmount);
        _accountFee(ethAmount, feeAmount);
    }

    /// @dev tx.origin identifies the EOA behind the router. Used for game identity
    ///      only, never authorization.
    function _processQualifyingBuy(uint256 ethSpent) internal {
        if (ethSpent < minQualifyingBuy) return;
        if (block.number <= lastBuyBlock[tx.origin] + COOLDOWN_BLOCKS) return;

        lastBuyer = tx.origin;
        lastBuyBlock[tx.origin] = block.number;

        uint256 remaining = roundEndsAt > block.timestamp
            ? roundEndsAt - block.timestamp
            : 0;
        uint256 linearExt = (ethSpent * EXTENSION_COEF) / 1e18;
        uint256 cappedExt = (remaining * EXTENSION_CAP_BPS) / 10_000;
        uint256 extension = linearExt < cappedExt ? linearExt : cappedExt;

        uint256 newEnd = roundEndsAt + extension;
        uint256 hardCap = block.timestamp + MAX_TIMER;
        if (newEnd > hardCap) newEnd = hardCap;
        roundEndsAt = newEnd;

        emit BuyQualified(tx.origin, ethSpent, roundEndsAt, jackpot, currentRound);
    }

    // ───────────────────────────────────────────────────────────────
    // Fee accounting
    // ───────────────────────────────────────────────────────────────

    /// @dev Protocol and dividend portions are fixed bps of the ETH swap amount;
    ///      jackpot receives the remainder, so launch-phase elevated fees scale
    ///      the jackpot while protocol + dividend stay flat.
    function _accountFee(uint256 ethAmount, uint256 feeTaken) internal {
        uint256 protocolPortion = (ethAmount * PROTOCOL_BPS_OF_SWAP) / 10_000;
        uint256 dividendPortion = (ethAmount * DIVIDEND_BPS_OF_SWAP) / 10_000;

        if (protocolPortion + dividendPortion > feeTaken) {
            if (protocolPortion > feeTaken) {
                protocolPortion = feeTaken;
                dividendPortion = 0;
            } else {
                dividendPortion = feeTaken - protocolPortion;
            }
        }

        uint256 jackpotPortion = feeTaken - protocolPortion - dividendPortion;

        accumulatedProtocolFees += protocolPortion;
        totalProtocolFeesEarned += protocolPortion;

        if (dividendPortion > 0) {
            bool routed = _routeDividends(dividendPortion);
            if (!routed) {
                jackpotPortion += dividendPortion;
                totalDividendsRedirected += dividendPortion;
                emit DividendsRedirectedToJackpot(dividendPortion);
                dividendPortion = 0;
            } else {
                totalDividendsRouted += dividendPortion;
            }
        }

        jackpot += jackpotPortion;

        emit FeesCollected(protocolPortion, jackpotPortion, dividendPortion);
    }

    /// @dev Returns false if there are no eligible holders or distribute reverts,
    ///      so the caller can redirect the dividend portion to the jackpot.
    function _routeDividends(uint256 amount) internal returns (bool) {
        try IDividendToken(gameToken).effectiveSupply() returns (uint256 eSupply) {
            if (eSupply == 0) return false;
        } catch {
            return false;
        }

        try IDividendToken(gameToken).distributeDividends{value: amount}() {
            return true;
        } catch {
            return false;
        }
    }

    // ───────────────────────────────────────────────────────────────
    // Round logic
    // ───────────────────────────────────────────────────────────────

    function _startFirstRound() internal {
        gameStarted = true;
        currentRound = 1;
        roundEndsAt = block.timestamp + INITIAL_TIMER;
        emit GameStarted(currentRound, roundEndsAt, jackpot);
    }

    function _settleRound() internal nonReentrant {
        uint256 payout = (jackpot * WINNER_SHARE_BPS) / 10_000;
        uint256 seed = jackpot - payout;
        address winner = lastBuyer;
        uint256 settledRound = currentRound;

        lastBuyer = address(0);
        jackpot = seed;
        currentRound++;
        roundEndsAt = block.timestamp + INITIAL_TIMER;

        (bool success, ) = payable(winner).call{value: payout, gas: FAILED_PAYOUT_GAS}("");

        if (success) {
            totalJackpotsPaid += payout;
            emit WinnerPaid(settledRound, winner, payout);
        } else {
            (bool redirSuccess, ) = payable(feeRecipient).call{value: payout}("");
            if (redirSuccess) {
                totalJackpotsPaid += payout;
                emit PayoutFailedRedirected(settledRound, winner, payout, feeRecipient);
            } else {
                jackpot += payout;
            }
        }

        emit GameStarted(currentRound, roundEndsAt, jackpot);
    }

    function _getCurrentFeeBps(bool /* isBuy */) internal view returns (uint256) {
        if (launchTimestamp == 0) return 0;
        uint256 elapsed = block.timestamp - launchTimestamp;
        if (elapsed < 2 minutes)  return 3000;
        if (elapsed < 5 minutes)  return 2000;
        if (elapsed < 10 minutes) return 1000;
        return 470;
    }

    // ───────────────────────────────────────────────────────────────
    // View helpers
    // ───────────────────────────────────────────────────────────────

    function getCurrentFeeBps(bool isBuy) external view returns (uint256) {
        return _getCurrentFeeBps(isBuy);
    }

    function getTimeRemaining() external view returns (uint256) {
        if (!gameStarted || block.timestamp >= roundEndsAt) return 0;
        return roundEndsAt - block.timestamp;
    }

    function getLaunchPhaseRemaining() external view returns (uint256) {
        if (launchTimestamp == 0) return LAUNCH_DURATION;
        uint256 end = launchTimestamp + LAUNCH_DURATION;
        if (block.timestamp >= end) return 0;
        return end - block.timestamp;
    }

    function getRoundInfo()
        external
        view
        returns (
            uint256 round,
            address lastBuyer_,
            uint256 timerRemaining,
            uint256 currentJackpot,
            bool launchPhaseActive,
            bool isPaused
        )
    {
        round = currentRound;
        lastBuyer_ = lastBuyer;
        timerRemaining = (!gameStarted || block.timestamp >= roundEndsAt)
            ? 0
            : roundEndsAt - block.timestamp;
        currentJackpot = jackpot;
        launchPhaseActive = launchTimestamp != 0 && block.timestamp < launchTimestamp + LAUNCH_DURATION;
        isPaused = paused;
    }

    // ───────────────────────────────────────────────────────────────
    // Admin
    // ───────────────────────────────────────────────────────────────

    function emergencyPause() external onlyOwner {
        paused = true;
        emit EmergencyPaused();
    }

    function emergencyUnpause() external onlyOwner {
        paused = false;
        emit EmergencyUnpaused();
    }

    function updateMinQualifyingBuy(uint256 newMin) external onlyOwner {
        if (newMin < MIN_BUY_FLOOR || newMin > MIN_BUY_CEILING) revert MinBuyOutOfRange();
        minQualifyingBuy = newMin;
        emit MinBuyUpdated(newMin);
    }

    function updateFeeRecipient(address newRecipient) external onlyOwner {
        if (newRecipient == address(0)) revert ZeroAddress();
        feeRecipient = newRecipient;
        emit FeeRecipientUpdated(newRecipient);
    }

    function rescueToken(address token, uint256 amount) external onlyOwner {
        if (token == gameToken) revert CannotRescueGameToken();
        if (token == address(0)) revert CannotRescueEthThisWay();
        IERC20(token).transfer(owner(), amount);
    }

    function emergencyForceNextRound() external onlyOwner {
        if (!gameStarted) revert RoundStillActive();
        if (block.timestamp <= roundEndsAt) revert RoundStillActive();
        if (lastBuyer == address(0)) {
            currentRound++;
            roundEndsAt = block.timestamp + INITIAL_TIMER;
            emit GameStarted(currentRound, roundEndsAt, jackpot);
        } else {
            _settleRound();
        }
    }

    function withdrawProtocolFees() external nonReentrant {
        if (msg.sender != feeRecipient) revert NotFeeRecipient();
        uint256 amount = accumulatedProtocolFees;
        accumulatedProtocolFees = 0;
        (bool success, ) = payable(feeRecipient).call{value: amount}("");
        require(success, "withdraw failed");
        emit ProtocolFeesWithdrawn(feeRecipient, amount);
    }

    receive() external payable {}
}