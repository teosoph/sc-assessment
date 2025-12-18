// SPDX-License-Identifier: MIT
pragma solidity 0.7.0;

import "./IERC20.sol";
import "./IMintableToken.sol";
import "./IDividends.sol";
import "./SafeMath.sol";

/**
 * @title Token
 * @notice Educational ERC-20-like token “similar to WETH”, written for Solidity 0.7.0.
 *
 * ## Key smart-contract rules (why this code is structured this way)
 * - **Determinism**: the contract does not “call the internet” or use randomness; behavior depends only
 *   on transaction inputs and current chain state.
 * - **Checks / Effects / Interactions (CEI)**: validate with `require(...)`, update state, and only then
 *   perform external calls (ETH transfers). This reduces reentrancy risk.
 * - **Reentrancy**: an external `call{value: ...}` can re-enter this contract. Therefore in `burn` /
 *   `withdrawDividend` we update/zero state first, then transfer ETH.
 * - **Overflow/Underflow**: Solidity 0.7.x does *not* check arithmetic by default, so `SafeMath` is used.
 * - **Gas / scalability**: iterating the holder list in `recordDividend` can be expensive and become a DoS
 *   vector with many holders. For this assignment it is acceptable and covered by tests.
 */
contract Token is IERC20, IMintableToken, IDividends {
    // ------------------------------------------ //
    // ----- BEGIN: DO NOT EDIT THIS SECTION ---- //
    // ------------------------------------------ //
    using SafeMath for uint256;
    uint256 public totalSupply;
    uint256 public decimals = 18;
    string public name = "Test token";
    string public symbol = "TEST";
    mapping(address => uint256) public balanceOf;
    // ------------------------------------------ //
    // ----- END: DO NOT EDIT THIS SECTION ------ //
    // ------------------------------------------ //

    /// @dev allowances[owner][spender] -> how much `spender` can spend from `owner`.
    /// A full ERC-20 would also emit Approval events; for this assignment the logic is sufficient.
    mapping(address => mapping(address => uint256)) private allowances;

    /**
     * @dev List of holders with a non-zero balance (used to allocate dividends).
     *
     * Important gas pattern:
     * - We keep an **address array** + an **index map** to support O(1) add/remove.
     * - `tokenHolderIndex` stores a **1-based index** (0 = “not in list”), so we can use 0 as a sentinel.
     * - For removal we use **swap-and-pop** (swap removed element with the last and pop),
     *   so removal is O(1) without shifting the entire array.
     */
    address[] private tokenHolders;
    mapping(address => uint256) private tokenHolderIndex;

    /// @dev withdrawableDividends[payee] -> how much ETH can be withdrawn (accrued so far).
    /// Dividends are “attached” to the address even if tokens are later transferred/burned.
    mapping(address => uint256) private withdrawableDividends;

    // IERC20

    /**
     * @notice Returns allowance granted by `owner` to `spender`.
     * @dev Read-only, no side effects.
     */
    function allowance(
        address owner,
        address spender
    ) external view override returns (uint256) {
        return allowances[owner][spender];
    }

    /**
     * @notice Transfers tokens to another address.
     * @dev Important: tokens are a wrapper over ETH, but **transfer does not move ETH**,
     * it only updates accounting. ETH stays on this contract and is redeemed via `burn`.
     */
    function transfer(
        address to,
        uint256 value
    ) external override returns (bool) {
        _transfer(msg.sender, to, value);
        return true;
    }

    /**
     * @notice Sets allowance for `spender`.
     * @dev Classic ERC-20 has a known approve race-condition when changing allowance.
     * A common mitigation is setting to 0 first, then setting the new value. Not required by tests here.
     */
    function approve(
        address spender,
        uint256 value
    ) external override returns (bool) {
        allowances[msg.sender][spender] = value;
        return true;
    }

    /**
     * @notice Transfers tokens using allowance (`transferFrom`).
     * @dev Rule: check/decrease allowance first, then perform the transfer.
     */
    function transferFrom(
        address from,
        address to,
        uint256 value
    ) external override returns (bool) {
        uint256 currentAllowance = allowances[from][msg.sender];
        require(
            currentAllowance >= value,
            "ERC20: transfer amount exceeds allowance"
        );

        allowances[from][msg.sender] = currentAllowance.sub(value);
        _transfer(from, to, value);
        return true;
    }

    // IMintableToken

    /**
     * @notice Deposit ETH -> mint tokens 1:1 to `msg.sender`.
     * @dev Checks: `msg.value > 0`. Effects: increase `balanceOf` and `totalSupply`.
     * No external calls are made, so reentrancy is not a concern here.
     */
    function mint() external payable override {
        require(msg.value > 0, "Mint: no ETH supplied");

        uint256 previousBalance = balanceOf[msg.sender];
        balanceOf[msg.sender] = previousBalance.add(msg.value);
        totalSupply = totalSupply.add(msg.value);

        _updateTokenHolder(msg.sender, previousBalance, balanceOf[msg.sender]);
    }

    /**
     * @notice Burn the caller's entire balance and send the equivalent ETH to `dest`.
     * @dev CEI:
     * - Checks: caller has a balance.
     * - Effects: zero the balance and decrease supply.
     * - Interactions: transfer ETH using a low-level `call`.
     *
     * Why `call` instead of `transfer`/`send`:
     * - `transfer` hard-limits gas (2300) and can break with gas cost changes.
     * - `call` is more flexible but requires careful CEI (which we follow here).
     */
    function burn(address payable dest) external override {
        uint256 burnAmount = balanceOf[msg.sender];
        require(burnAmount > 0, "Burn: no balance");

        balanceOf[msg.sender] = 0;
        totalSupply = totalSupply.sub(burnAmount);

        _updateTokenHolder(msg.sender, burnAmount, 0);

        (bool ok, ) = dest.call{value: burnAmount}("");
        require(ok, "Burn: ETH transfer failed");
    }

    // IDividends

    /// @notice Number of holders with non-zero balance (used for iterating in `recordDividend`).
    function getNumTokenHolders() external view override returns (uint256) {
        return tokenHolders.length;
    }

    /**
     * @notice Returns the holder address by 1-based index, otherwise `address(0)`.
     * @dev 1-based indexing is chosen to match tests and keep the interface simple.
     */
    function getTokenHolder(
        uint256 index
    ) external view override returns (address) {
        if (index == 0 || index > tokenHolders.length) {
            return address(0);
        }
        return tokenHolders[index - 1];
    }

    /**
     * @notice Record dividends: allocate `msg.value` proportionally to holder balances.
     * @dev
     * - Checks: `msg.value > 0`, `totalSupply > 0`.
     * - Effects: increase `withdrawableDividends[holder]`.
     *
     * Math note:
     * - Integer division can leave remainder “dust” on the contract balance.
     * - This is fine for the assignment; alternatives include carrying remainders, using fixed-point, etc.
     */
    function recordDividend() external payable override {
        require(msg.value > 0, "Dividend: no ETH supplied");
        require(totalSupply > 0, "Dividend: no supply");

        uint256 supply = totalSupply;
        uint256 dividendAmount = msg.value;
        uint256 numHolders = tokenHolders.length;

        for (uint256 i = 0; i < numHolders; i = i.add(1)) {
            address holder = tokenHolders[i];
            uint256 holderBalance = balanceOf[holder];
            if (holderBalance == 0) {
                continue;
            }
            uint256 payout = dividendAmount.mul(holderBalance).div(supply);
            if (payout == 0) {
                continue;
            }
            withdrawableDividends[holder] = withdrawableDividends[holder].add(
                payout
            );
        }
    }

    /// @notice How much dividend ETH `payee` can withdraw right now.
    function getWithdrawableDividend(
        address payee
    ) external view override returns (uint256) {
        return withdrawableDividends[payee];
    }

    /**
     * @notice Withdraw dividends accrued for the caller to `dest`.
     * @dev CEI + reentrancy safety:
     * - Read `payout` and zero storage first (effects),
     * - Then perform the external call (interactions).
     */
    function withdrawDividend(address payable dest) external override {
        uint256 payout = withdrawableDividends[msg.sender];
        withdrawableDividends[msg.sender] = 0;

        if (payout == 0) {
            return;
        }

        (bool ok, ) = dest.call{value: payout}("");
        require(ok, "Dividend: ETH transfer failed");
    }

    /**
     * @dev Internal token transfer.
     * Rules:
     * - Cannot transfer to `address(0)`.
     * - Cannot transfer more than the current balance.
     * - Update the holder registry for both `from` and `to`.
     */
    function _transfer(address from, address to, uint256 value) internal {
        require(to != address(0), "ERC20: transfer to the zero address");
        require(
            balanceOf[from] >= value,
            "ERC20: transfer amount exceeds balance"
        );

        if (value == 0) {
            return;
        }

        uint256 fromPreviousBalance = balanceOf[from];
        uint256 toPreviousBalance = balanceOf[to];

        balanceOf[from] = fromPreviousBalance.sub(value);
        balanceOf[to] = toPreviousBalance.add(value);

        _updateTokenHolder(from, fromPreviousBalance, balanceOf[from]);
        _updateTokenHolder(to, toPreviousBalance, balanceOf[to]);
    }

    /// @dev Adds/removes an address in `tokenHolders` when its balance crosses 0.
    function _updateTokenHolder(
        address holder,
        uint256 previousBalance,
        uint256 newBalance
    ) internal {
        if (previousBalance == 0 && newBalance > 0) {
            _addTokenHolder(holder);
            return;
        }

        if (previousBalance > 0 && newBalance == 0) {
            _removeTokenHolder(holder);
            return;
        }
    }

    /// @dev Only add if the address is not already present (1-based index == 0).
    function _addTokenHolder(address holder) internal {
        if (tokenHolderIndex[holder] != 0) {
            return;
        }

        tokenHolders.push(holder);
        tokenHolderIndex[holder] = tokenHolders.length;
    }

    /**
     * @dev O(1) array removal via swap-and-pop.
     * Must update the index of the moved last element.
     */
    function _removeTokenHolder(address holder) internal {
        uint256 holderIndex = tokenHolderIndex[holder];
        if (holderIndex == 0) {
            return;
        }

        uint256 arrayIndex = holderIndex.sub(1);
        uint256 lastIndex = tokenHolders.length.sub(1);

        if (arrayIndex != lastIndex) {
            address lastHolder = tokenHolders[lastIndex];
            tokenHolders[arrayIndex] = lastHolder;
            tokenHolderIndex[lastHolder] = holderIndex;
        }

        tokenHolders.pop();
        tokenHolderIndex[holder] = 0;
    }
}
