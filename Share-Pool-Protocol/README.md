# yield-vault-protocol

A decentralized SIP-010 token staking protocol built on the Stacks blockchain. It allows users to deposit tokens into managed liquidity vaults, accumulate block-height-based yield at configurable annual basis-point rates, and withdraw their principal plus accrued rewards through a proportional share-based accounting system.

---

## Table of Contents

- [Overview](#overview)
- [Architecture](#architecture)
- [Constants and Error Codes](#constants-and-error-codes)
- [Data Structures](#data-structures)
- [Read-Only Functions](#read-only-functions)
- [Public Functions](#public-functions)
- [Yield Calculation](#yield-calculation)
- [Admin Controls](#admin-controls)
- [Security Considerations](#security-considerations)
- [Deployment](#deployment)

---

## Overview

The yield-vault-protocol enables the following core workflow:

1. The protocol deployer creates one or more vaults, each configured to accept a specific SIP-010 token and accrue yield at a defined annual rate.
2. Users deposit tokens into a vault and receive a proportional number of shares representing their stake.
3. Yield accrues continuously based on the number of Stacks blocks elapsed since the user's last harvest.
4. Users may claim accrued yield independently or redeem their shares to receive both principal and yield in a single withdrawal.

---

## Architecture

### Share-Based Accounting

The protocol uses a share model to track depositor ownership. When a user deposits tokens:

- If the vault has no existing deposits, shares are minted 1:1 with the deposit amount.
- If the vault already holds tokens, shares are minted proportionally: `shares = (deposit * total_shares) / total_deposits`.

This ensures that all depositors receive a fair allocation relative to the total pool, regardless of when they enter.

### Block-Height Yield

Yield is calculated based on elapsed Stacks blocks since the user's last harvest block. The formula uses an annualized divisor of `525,600,000`, derived from an assumed 52,560 blocks per year multiplied by 10,000 basis points.

---

## Constants and Error Codes

| Constant | Value | Description |
|---|---|---|
| `annualized-block-basis-divisor` | `u525600000` | Divisor for yield calculation (52,560 blocks/year x 10,000 bps) |
| `ERR-UNAUTHORIZED-ACCESS` | `err u100` | Caller is not the protocol deployer |
| `ERR-FORBIDDEN-OPERATION` | `err u101` | Operation not permitted for this caller or context |
| `ERR-INVALID-PARAMETER` | `err u102` | A supplied parameter failed validation |
| `ERR-INADEQUATE-BALANCE` | `err u103` | Vault has insufficient token balance for the withdrawal |
| `ERR-VAULT-NOT-FOUND` | `err u104` | No vault exists with the given ID, or vault is not active |
| `ERR-INADEQUATE-SHARES` | `err u105` | Depositor does not hold enough shares to redeem |
| `ERR-PROTOCOL-SUSPENDED` | `err u106` | The protocol is currently paused |
| `ERR-TOKEN-TRANSFER-FAILED` | `err u107` | The SIP-010 token transfer call failed |
| `ERR-SHARES-CALCULATION-FAILED` | `err u108` | Share minting calculation produced zero shares |

---

## Data Structures

### vault-registry

Stores the configuration and state of each vault.

| Field | Type | Description |
|---|---|---|
| `accepted-token-address` | `principal` | The SIP-010 token contract this vault accepts |
| `total-deposited-tokens` | `uint` | Total tokens currently held in the vault |
| `total-issued-shares` | `uint` | Total shares currently in circulation |
| `yield-rate-in-basis-points` | `uint` | Annual yield rate expressed in basis points |
| `last-rate-update-block` | `uint` | Block height at which the yield rate was last changed |
| `is-vault-accepting-deposits` | `bool` | Whether the vault is open for deposits and withdrawals |
| `minimum-deposit-amount` | `uint` | Minimum token amount required per deposit |
| `vault-name` | `string-ascii 50` | Human-readable name for the vault |

### depositor-share-ledger

Tracks each depositor's position within a given vault.

| Field | Type | Description |
|---|---|---|
| `share-balance` | `uint` | Number of shares the depositor currently holds |
| `deposit-entry-block` | `uint` | Block height of the depositor's first deposit into this vault |
| `last-yield-harvest-block` | `uint` | Block height at which yield was last claimed or reset |

### vault-admin-whitelist

Maps vault IDs and admin addresses to an authorization flag.

| Field | Type | Description |
|---|---|---|
| `vault-id` | `uint` | The vault identifier |
| `admin-address` | `principal` | The address being granted admin rights |
| `is-authorized` | `bool` | Whether the address holds admin rights for this vault |

---

## Read-Only Functions

### get-vault-details

```
(get-vault-details (vault-id uint))
```

Returns the full vault record for the given ID, or `none` if it does not exist.

---

### get-depositor-position

```
(get-depositor-position (depositor principal) (vault-id uint))
```

Returns the depositor's share ledger entry for the specified vault, or `none` if no position exists.

---

### get-total-vaults

```
(get-total-vaults)
```

Returns the total number of vaults that have been created.

---

### is-protocol-paused

```
(is-protocol-paused)
```

Returns `true` if the protocol is currently halted, `false` otherwise.

---

### calculate-share-redemption-value

```
(calculate-share-redemption-value (vault-id uint) (shares-to-value uint))
```

Returns the token value of the given number of shares based on the current vault state. Returns `0` if no shares have been issued yet.

---

### calculate-pending-yield

```
(calculate-pending-yield (depositor principal) (vault-id uint))
```

Returns the amount of yield accrued by the depositor since their last harvest block. Returns `0` if the depositor holds no shares.

---

## Public Functions

### deposit-to-vault

```
(deposit-to-vault (vault-id uint) (deposit-amount uint) (token-contract <sip-010-token-trait>))
```

Deposits tokens into the specified vault and mints shares to the caller.

**Requirements:**
- Protocol must not be paused.
- Vault must exist and be accepting deposits.
- `deposit-amount` must be greater than zero and meet the vault's minimum deposit threshold.
- `token-contract` must match the vault's accepted token address.
- The minted share amount must be greater than zero.

**Returns:** The number of shares minted on success.

---

### withdraw-from-vault

```
(withdraw-from-vault (vault-id uint) (shares-to-redeem uint) (token-contract <sip-010-token-trait>))
```

Redeems the specified number of shares and transfers the corresponding principal plus all pending yield to the caller.

**Requirements:**
- Protocol must not be paused.
- Vault must exist and be accepting deposits.
- `shares-to-redeem` must be greater than zero.
- Caller must hold at least `shares-to-redeem` shares.
- Vault must hold enough tokens to cover the total withdrawal (principal plus yield).
- `token-contract` must match the vault's accepted token address.

**Behavior:**
- The vault's total deposited tokens are reduced by the principal amount only (yield is treated as an additional disbursement).
- The vault's total issued shares are reduced by the redeemed amount.
- If the caller's share balance reaches zero after redemption, their ledger entry is deleted.

**Returns:** The total token amount transferred (principal plus yield) on success.

---

### claim-vault-yield

```
(claim-vault-yield (vault-id uint) (token-contract <sip-010-token-trait>))
```

Claims all pending yield for the caller without redeeming any shares. The caller's `last-yield-harvest-block` is updated to the current block height.

**Requirements:**
- Protocol must not be paused.
- Vault must exist and be accepting deposits.
- Pending yield must be greater than zero.
- `token-contract` must match the vault's accepted token address.

**Returns:** The amount of yield claimed on success.

---

## Yield Calculation

Yield is calculated using the following formula:

```
accrued_yield = (share_underlying_value * yield_rate_bps * blocks_elapsed) / annualized_block_basis_divisor
```

Where:

- `share_underlying_value` is the token value of the depositor's shares at the time of calculation.
- `yield_rate_bps` is the vault's current annual yield rate in basis points.
- `blocks_elapsed` is the number of blocks since the depositor's last harvest.
- `annualized_block_basis_divisor` is `525,600,000` (52,560 blocks/year x 10,000 basis points).

Note that the yield rate used is always the current rate, not a time-weighted average. Changes to the yield rate take effect immediately for all future yield accrual.

---

## Admin Controls

All admin functions are restricted to the `protocol-deployer` unless otherwise noted.

### create-vault

```
(create-vault (token-contract <sip-010-token-trait>) (annual-yield-basis-points uint) (min-deposit-threshold uint) (display-name (string-ascii 50)))
```

Creates a new vault. The deployer is automatically added as an admin for the new vault.

**Constraints:**
- `annual-yield-basis-points` must be greater than zero.
- `token-contract` must be a standard principal.
- `min-deposit-threshold` must not exceed `1,000,000,000,000,000`.
- `display-name` must be non-empty.

---

### update-vault-yield-rate

```
(update-vault-yield-rate (vault-id uint) (new-yield-basis-points uint))
```

Updates the yield rate for an existing vault. Callable by the protocol deployer or any address whitelisted as a vault admin.

**Constraints:**
- `new-yield-basis-points` must be greater than zero.
- `vault-id` must reference an existing vault.

---

### add-vault-admin

```
(add-vault-admin (vault-id uint) (new-admin principal))
```

Grants admin rights for a vault to a new principal. Only callable by the protocol deployer.

---

### remove-vault-admin

```
(remove-vault-admin (vault-id uint) (admin-to-remove principal))
```

Revokes admin rights for a vault from the specified principal. Only callable by the protocol deployer.

---

### pause-protocol

```
(pause-protocol)
```

Halts all deposit, withdrawal, and yield claim operations across the entire protocol. Only callable by the protocol deployer.

---

### unpause-protocol

```
(unpause-protocol)
```

Resumes normal protocol operations. Only callable by the protocol deployer.

---

### emergency-recover-tokens

```
(emergency-recover-tokens (token-contract <sip-010-token-trait>) (amount-to-recover uint))
```

Transfers tokens from the contract to the protocol deployer. Intended for use in emergency scenarios only. Only callable by the protocol deployer.

---