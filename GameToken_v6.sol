// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title GameToken
/// @notice ERC-20 with ETH dividend distribution.
/// @dev Holders earn ETH pro-rata from every swap that pays into the paired
///      Uniswap V4 pool. The hook is the only authorized distributor.
contract GameToken is ERC20, Ownable, ReentrancyGuard {
    // ───────────────────────────────────────────────────────────────
    // State
    // ───────────────────────────────────────────────────────────────

    uint256 public constant TOTAL_SUPPLY = 1_000_000_000 * 1e18;
    uint256 private constant MAGNITUDE = 2**128;

    uint256 public magnifiedDividendPerShare;
    mapping(address => int256) public magnifiedDividendCorrections;
    mapping(address => uint256) public withdrawnDividends;

    uint256 public totalDividendsDistributed;
    uint256 public totalDividendsClaimed;

    mapping(address => bool) public isExcludedFromDividends;
    uint256 public excludedSupply;

    address public lotteryHook;

    // ───────────────────────────────────────────────────────────────
    // Events
    // ───────────────────────────────────────────────────────────────

    event DividendsDistributed(address indexed from, uint256 weiAmount);
    event DividendWithdrawn(address indexed to, uint256 weiAmount);
    event ExcludedFromDividends(address indexed account, bool excluded);
    event HookSet(address indexed hook);

    // ───────────────────────────────────────────────────────────────
    // Errors
    // ───────────────────────────────────────────────────────────────

    error OnlyHook();
    error NothingToDistribute();
    error NoEffectiveSupply();
    error HookAlreadySet();
    error ZeroAddress();

    // ───────────────────────────────────────────────────────────────
    // Constructor
    // ───────────────────────────────────────────────────────────────

    constructor(string memory name_, string memory symbol_)
        ERC20(name_, symbol_)
        Ownable(msg.sender)
    {
        _mint(msg.sender, TOTAL_SUPPLY);
    }

    // ───────────────────────────────────────────────────────────────
    // Hook wiring (one-time)
    // ───────────────────────────────────────────────────────────────

    function setLotteryHook(address _hook) external onlyOwner {
        if (_hook == address(0)) revert ZeroAddress();
        if (lotteryHook != address(0)) revert HookAlreadySet();
        lotteryHook = _hook;
        emit HookSet(_hook);
    }

    // ───────────────────────────────────────────────────────────────
    // Dividend exclusions
    // ───────────────────────────────────────────────────────────────

    function setExcludedFromDividends(address account, bool excluded) external onlyOwner {
        if (isExcludedFromDividends[account] == excluded) return;

        if (!excluded) {
            magnifiedDividendCorrections[account] =
                -int256(magnifiedDividendPerShare * balanceOf(account));
        } else {
            withdrawnDividends[account] = accumulativeDividendOf(account);
        }

        isExcludedFromDividends[account] = excluded;

        uint256 bal = balanceOf(account);
        if (bal > 0) {
            if (excluded) {
                excludedSupply += bal;
            } else {
                excludedSupply -= bal;
            }
        }

        emit ExcludedFromDividends(account, excluded);
    }

    // ───────────────────────────────────────────────────────────────
    // Dividend distribution (hook-only)
    // ───────────────────────────────────────────────────────────────

    function distributeDividends() external payable {
        if (msg.sender != lotteryHook) revert OnlyHook();
        if (msg.value == 0) revert NothingToDistribute();

        uint256 eSupply = effectiveSupply();
        if (eSupply == 0) revert NoEffectiveSupply();

        magnifiedDividendPerShare += (msg.value * MAGNITUDE) / eSupply;
        totalDividendsDistributed += msg.value;

        emit DividendsDistributed(msg.sender, msg.value);
    }

    // ───────────────────────────────────────────────────────────────
    // Dividend claiming
    // ───────────────────────────────────────────────────────────────

    function claimDividends() external nonReentrant {
        uint256 withdrawable = withdrawableDividendOf(msg.sender);
        if (withdrawable == 0) return;

        withdrawnDividends[msg.sender] += withdrawable;
        totalDividendsClaimed += withdrawable;

        (bool success, ) = payable(msg.sender).call{value: withdrawable}("");
        if (!success) {
            withdrawnDividends[msg.sender] -= withdrawable;
            totalDividendsClaimed -= withdrawable;
            revert("dividend transfer failed");
        }

        emit DividendWithdrawn(msg.sender, withdrawable);
    }

    // ───────────────────────────────────────────────────────────────
    // Dividend views
    // ───────────────────────────────────────────────────────────────

    function withdrawableDividendOf(address account) public view returns (uint256) {
        if (isExcludedFromDividends[account]) return 0;
        return accumulativeDividendOf(account) - withdrawnDividends[account];
    }

    function accumulativeDividendOf(address account) public view returns (uint256) {
        if (isExcludedFromDividends[account]) return withdrawnDividends[account];

        int256 magnified = int256(magnifiedDividendPerShare * balanceOf(account))
            + magnifiedDividendCorrections[account];

        if (magnified < 0) return 0;
        return uint256(magnified) / MAGNITUDE;
    }

    function effectiveSupply() public view returns (uint256) {
        return totalSupply() - excludedSupply;
    }

    function totalUnclaimedDividends() external view returns (uint256) {
        return totalDividendsDistributed - totalDividendsClaimed;
    }

    // ───────────────────────────────────────────────────────────────
    // Transfer override (checkpoints dividends on balance change)
    // ───────────────────────────────────────────────────────────────

    function _update(address from, address to, uint256 amount) internal override {
        if (from != address(0) && !isExcludedFromDividends[from]) {
            magnifiedDividendCorrections[from] +=
                int256(magnifiedDividendPerShare * amount);
        }
        if (to != address(0) && !isExcludedFromDividends[to]) {
            magnifiedDividendCorrections[to] -=
                int256(magnifiedDividendPerShare * amount);
        }

        if (from != address(0) && isExcludedFromDividends[from]) {
            excludedSupply -= amount;
        }
        if (to != address(0) && isExcludedFromDividends[to]) {
            excludedSupply += amount;
        }

        super._update(from, to, amount);
    }
}