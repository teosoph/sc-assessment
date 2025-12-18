## `Token` contract tests

This document explains what the unit tests in `test/token.test.js` verify, and what requirements (invariants) they impose on the smart contract `contracts/Token.sol`.

### How to run

- **Run tests**: `pnpm run test`
- **Compile**: `pnpm run compile`

The tests use the Truffle-style API (`artifacts.require`, `contract(...)`) executed by Hardhat (`hardhat test`). Assertions use `chai` + `chai-as-promised` (e.g. `should.be.rejected`).

### Helper functions

#### `getBalance(addr)`
- File: `test/utils/index.js`
- Calls `web3.eth.getBalance(addr)` and returns a `BN` (`utils.toBN(...)`) so comparisons are done in wei correctly.

#### `assertHolderList(token, ...addresses)`
- File: `test/token.test.js`
- Logic:
  - Reads `n = token.getNumTokenHolders()`.
  - Fetches `token.getTokenHolder(i)` for **1-based** indices `i = 1..n`.
  - Sorts returned and expected addresses (lower-cased) and compares them.
- Implication: the contract must maintain a **list of token holders with non-zero balance**, accessible via 1-based indexing.

---

## Test suite (in order)

### 1) `has default values`
Verifies default token metadata:
- `name() == "Test token"`
- `symbol() == "TEST"`
- `decimals() == "18"` (note: the test compares as a string)
- `totalSupply() == "0"`

### 2) `can be minted`
Verifies WETH-like minting (deposit ETH → mint tokens 1:1):
- `mint()` **without ETH** must be rejected.
- `mint({ value: 23 })`:
  - `balanceOf(accounts[0]) == 23`
  - `totalSupply() == 23`
- Second `mint({ value: 50 })` (same address):
  - balance increases (23 + 50 = 73)
  - supply increases (73)
- Contract ETH balance must match totalSupply:
  - `getBalance(token.address) == 73`
- Minting from another account (`from: accounts[1]`) is independent:
  - `balanceOf(accounts[1]) == 50`, supply becomes `123`
  - `getBalance(token.address) == 123`

**Requirement**: tokens are minted exactly equal to `msg.value`, and the ETH really stays on the contract balance.

### 3) `can be burnt`
Verifies burn logic (burn → return ETH):
- Mint `accounts[0]=23` and `accounts[1]=50`, contract balance = `73`.
- Record pre ETH balance of `accounts[9]`.
- Call `burn(accounts[9])` from `accounts[0]` (default), which burns **the caller’s entire balance**.
- After burn:
  - contract balance must be `50` (ETH backing tokens of accounts[1] remains)
  - `accounts[9]` must receive `+23` wei

**Requirement**: `burn(dest)` must send ETH equal to burned tokens to `dest`.

---

## `once minted` block
Before each test in this `describe`:
- `mint({ value: 50 })` from `accounts[0]`
- `mint({ from: accounts[1], value: 50 })`
Total: supply = 100, two holders.

### 4) `can be transferred directly`
Verifies direct transfer:
- `transfer(accounts[2], 1, { from: accounts[1] })`:
  - `balanceOf(accounts[1]) == 49`
  - `balanceOf(accounts[2]) == 1`
  - `totalSupply() == 100` (transfer does not change supply)
- Attempt to transfer more than balance (`accounts[2]` tries `transfer(accounts[1], 2)`) must be rejected.

**Requirement**: cannot transfer more than the current balance.

### 5) `can be transferred indirectly`
Verifies allowance + `transferFrom`:
- `approve(accounts[1], 5)` then `allowance(accounts[0], accounts[1]) == 5`
- Overwrite allowance: `approve(accounts[1], 10)` → allowance becomes 10
- `transferFrom(accounts[0], accounts[2], 11, { from: accounts[1] })` must be rejected (exceeds allowance)
- `transferFrom(..., 9)` succeeds:
  - `balanceOf(accounts[0]) == 41`, `accounts[2] == 9`
  - allowance becomes `1`
- `transferFrom(..., 2)` rejected (allowance=1)
- `transferFrom(..., 1)` succeeds:
  - `balanceOf(accounts[0]) == 40`
  - `balanceOf(accounts[1]) == 51`
  - allowance becomes `0`

**Requirement**: allowance must be enforced and decreased correctly.

---

## Dividends (`recordDividend`, `withdrawDividend`) and holder list

### 6) `and disallows empty dividend`
- `recordDividend()` without ETH must be rejected.

**Requirement**: `recordDividend` requires `msg.value > 0`.

### 7) `and keeps track of holders when minting and burning`
Verifies holder list correctness during mint/burn + dividend distribution:
- Initially holders: `accounts[0]`, `accounts[1]`.
- `mint({ value: 100, from: accounts[2] })` adds `accounts[2]`.
- `burn(accounts[9])` from `accounts[0]` sets `accounts[0]` balance to 0 → it must be removed from holder list.
- Then:
  - `balanceOf(accounts[0]) == 0`, `accounts[1] == 50`, `accounts[2] == 100`
  - holder list: `accounts[1]`, `accounts[2]`
- `recordDividend({ from: accounts[5], value: 1500 })`:
  - with supply=150: `accounts[1]=50` → 1/3 → 500
  - `accounts[2]=100` → 2/3 → 1000
  - `accounts[0]` gets 0

**Requirement**: dividends are allocated proportional to balances at `recordDividend` time, and the holder list must not include zero-balance addresses.

### 8) `and keeps track of holders when transferring`
Verifies holder list during `transfer`/`transferFrom`:
- `transfer(accounts[2], 25)` from `accounts[0]`:
  - `accounts[0]=25`, `accounts[2]=25`
- `transfer(accounts[3], 0)` must not add `accounts[3]` as a holder
- `approve(accounts[0], 50, { from: accounts[1] })` then `transferFrom(accounts[1], accounts[2], 50)`:
  - `accounts[1]` becomes 0 and must be removed from holders
  - `accounts[2]` becomes 75
- Expected holder list: `accounts[0]`, `accounts[2]`
- `recordDividend(value: 1000)` with supply=100:
  - `accounts[0]=25` → 250
  - `accounts[2]=75` → 750
  - `accounts[1]=0`, `accounts[3]=0` → 0

**Requirement**: zero-balance holders are removed, and 0-value transfers do not add holders.

### 9) `and compounds the payouts`
Verifies dividends accumulate (they are added, not overwritten):
- After first `recordDividend(1000)` with proportions 25/50/25:
  - 250 / 500 / 250
- After balances change (transfer, mint, burn), second `recordDividend(90)` with supply=150:
  - `accounts[1]=100` → 60
  - `accounts[2]=50` → 30
- Expected: new payouts are added to previous values:
  - `accounts[0]` stays 250
  - `accounts[1]` becomes 560
  - `accounts[2]` becomes 280

**Requirement**: `withdrawableDividends[payee] += payout` (not `=`).

### 10) `and allows for withdrawals in-between payouts`
Verifies `withdrawDividend`:
- After `recordDividend(1000)` `accounts[1]` has withdrawable=500
- `withdrawDividend(accounts[9], { from: accounts[1] })`:
  - `accounts[9]` receives +500 wei
  - `accounts[1]` withdrawable resets to 0
  - others are unchanged

**Requirement**: withdrawal zeroes only the withdrawing address.

### 11) `and allows for withdrawals even after holder relinquishes tokens`
Verifies the key requirement: dividends are “attached” to the address even after it no longer holds tokens.
- After first `recordDividend(1000)` `accounts[1]` has withdrawable=500
- `accounts[1]` calls `burn(accounts[9])`:
  - `accounts[9]` receives +50 (ETH redemption)
  - `accounts[1]` is removed from the holder list
  - BUT `accounts[1]` still has withdrawable=500
- `withdrawDividend(accounts[9], { from: accounts[1] })`:
  - `accounts[9]` receives another +500
- Then `recordDividend(80)` is split only between current holders (accounts[0] and accounts[2]) equally:
  - `accounts[0]` becomes 250 + 40
  - `accounts[2]` becomes 250 + 40
  - `accounts[1]` stays 0 (no longer a holder)

**Requirement**: withdrawable dividends do not depend on current token balance; they depend on the moment they were accrued.

---

## Key expectations for `Token.sol`

- **WETH-like Mint/Burn**:
  - `mint()` requires `msg.value > 0` and increases `balanceOf[msg.sender]` and `totalSupply` by `msg.value`.
  - `burn(dest)` burns the caller’s **entire** balance and sends equivalent ETH to `dest`.
  - Contract ETH balance must match the total wrapped amount.

- **Minimal ERC-20 behavior**:
  - `transfer`/`transferFrom` must not allow negative balances.
  - `approve` sets allowance, `transferFrom` decreases allowance.

- **Holder registry**:
  - Contains **only** addresses with non-zero token balance.
  - Accessible via 1-based indexing using `getTokenHolder(i)`.
  - A `0` transfer must not add an “empty” holder.

- **Dividends**:
  - `recordDividend()` requires `msg.value > 0`.
  - Accrues `withdrawableDividends[holder] += msg.value * balanceOf[holder] / totalSupply`.
  - `withdrawDividend(dest)` transfers the accrued amount and resets it to 0.
  - Dividends remain withdrawable even if the address later relinquishes tokens.
