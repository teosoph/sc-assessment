## `Token` contract (`contracts/Token.sol`)

This document describes the `Token` contract implemented in `contracts/Token.sol`.

- **Solidity**: `pragma solidity 0.7.0;`
- **Concept**: an ERC-20-like token “similar to WETH”. Users deposit ETH → receive tokens 1:1, and can later burn tokens to redeem the underlying ETH.
- **Extra**: ETH dividends can be recorded and distributed to current token holders proportionally to their share of `totalSupply`.

> Note: this is a test-oriented implementation. It does not emit standard ERC-20 events and uses an O(n) loop for dividend distribution. A production design would typically use different patterns.

---

### 1) Interfaces and roles

`Token` implements 3 interfaces:

- **`IERC20`**: `allowance`, `transfer`, `approve`, `transferFrom`
- **`IMintableToken`**: `mint` (deposit ETH), `burn` (redeem ETH)
- **`IDividends`**: holder list access, dividend recording, dividend withdrawal

The contract has **no owner/admin roles** — any address can mint, record dividends (by paying ETH into the contract), and withdraw its own dividends.

---

### 2) Storage and invariants

#### Public fields (from the “do not edit” section)
- **`uint256 public totalSupply;`** — total token supply.
- **`uint256 public decimals = 18;`** — UI metadata.
- **`string public name = "Test token";`**
- **`string public symbol = "TEST";`**
- **`mapping(address => uint256) public balanceOf;`** — token balances.

#### Private fields
- **`allowances[owner][spender]`** — allowance for `transferFrom`.
- **`tokenHolders`** — array of addresses with **non-zero token balance**.
- **`tokenHolderIndex[addr]`** — index of the address in `tokenHolders`, stored as **1-based** (0 means “not present”).
- **`withdrawableDividends[addr]`** — accumulated dividends in wei, withdrawable by the address.

#### Key invariants
- The holder registry (`tokenHolders`) must contain only addresses with `balanceOf[addr] > 0`.
- `tokenHolderIndex` must be consistent with the array and uses **1-based indexing**.
- Dividends are **attached to addresses**: if an address has accrued `withdrawableDividends`, it stays withdrawable even if its token balance later becomes 0.

---

### 3) WETH-like mechanics

#### `mint()`
- **What it does**: accepts ETH (`payable`) and increases `balanceOf[msg.sender]` and `totalSupply` by `msg.value`.
- **Check**: `msg.value > 0`.
- **ETH backing**: ETH stays on the contract balance.
- **Holder registry update**: if the address balance goes from 0 to >0, it is added to `tokenHolders`.

#### `burn(address payable dest)`
- **What it does**: burns the caller’s **entire** token balance and sends equivalent ETH to `dest`.
- **Check**: caller balance > 0.
- **CEI (checks-effects-interactions)**:
  - validate inputs/state,
  - update `balanceOf`/`totalSupply`/holder list,
  - then perform the external ETH transfer via `dest.call{value: amount}("")`.

---

### 4) ERC-20-like functions

#### `transfer(to, value)`
- Transfers tokens between addresses (no ETH movement).
- Disallows `address(0)`.
- Disallows transferring more than balance.
- If `value == 0`, returns early (important for tests: a zero transfer must not add a holder).
- Updates the holder registry for both `from` and `to`.

#### `approve(spender, value)`
- Sets allowance: `allowances[msg.sender][spender] = value`.
- In production ERC-20 there is a known approve race-condition; the tests do not require mitigations.

#### `transferFrom(from, to, value)`
- Requires `allowances[from][msg.sender] >= value`.
- Decreases allowance by `value`.
- Calls `_transfer(from, to, value)`.

---

### 5) Holder registry

To efficiently enumerate holders for dividend distribution, the contract stores:

- `address[] tokenHolders`
- `mapping(address => uint256) tokenHolderIndex` (1-based)

#### Reading the list
- `getNumTokenHolders()` returns `tokenHolders.length`.
- `getTokenHolder(index)`:
  - uses **1-based** indexing (as required by tests),
  - returns `address(0)` when `index == 0` or `index > length`.

#### Add/remove behavior
- When a balance crosses 0, `_updateTokenHolder(holder, prev, next)` adds/removes the address.
- Add happens only once (when `tokenHolderIndex[holder] == 0`).
- Removal is O(1) using **swap-and-pop**:
  - replace removed element with the last one,
  - update the moved address index,
  - `pop()` the array.

---

### 6) Dividends

#### `recordDividend()`
- `payable`: the dividend amount is `msg.value`.
- Checks:
  - `msg.value > 0`
  - `totalSupply > 0`
- Distribution:
  - for each current holder `holder` use `balanceOf[holder]`
  - compute `payout = msg.value * balanceOf[holder] / totalSupply`
  - accrue `withdrawableDividends[holder] += payout`

**Rounding**: integer division can leave a remainder (“dust”) on the contract balance.

**Gas / DoS risk**: iterating over `tokenHolders` is O(n). With many holders it can run out of gas. This is expected for the assignment.

#### `getWithdrawableDividend(payee)`
- Returns the current accumulated value `withdrawableDividends[payee]`.

#### `withdrawDividend(dest)`
- Withdraws dividends **only for `msg.sender`** to `dest`.
- Uses CEI:
  - read `payout`,
  - set `withdrawableDividends[msg.sender] = 0`,
  - then perform the external ETH transfer with `call`.

---

### 7) Security notes (brief)

- **Reentrancy**: ETH transfers (`burn`, `withdrawDividend`) follow CEI.
- **Events**: no `Transfer/Approval` events — this is not a full ERC-20.
- **Dividends**: the O(n) approach does not scale; production designs often use an accumulator (“dividend per share”) to avoid iterating holders.

---

### 8) Relation to tests

For a detailed test walkthrough see `test/README.md`. The tests require:
- `mint`/`burn` implement ETH deposit/redemption 1:1.
- holder list contains only non-zero balances and is returned via 1-based `getTokenHolder(i)`.
- dividends are accrued proportionally at record time and remain withdrawable even after the address stops holding tokens.
