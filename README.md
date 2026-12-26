# NOC_SafeAdapter (V1.2: Universal Multi-Venue Atomic Settlement & 3-Wallet Escrow)

[![Foundry CI](https://github.com/noclabs-xyz/noc-safe-adapter/actions/workflows/ci.yml/badge.svg)](https://github.com/noclabs-xyz/noc-safe-adapter/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-emerald.svg)](LICENSE)

**Non-custodial, zero-deposit Gnosis Safe execution module enabling atomic Spot RFQ market making directly from a partner-owned Safe Smart Account across KyberSwap PMM, UniswapX, LI.FI OIF, CoW Swap (`GPv2Settlement`), 0x RFQ (`AllowanceHolder`), 1inch LOP, Bebop, and Arc `StableFX` / Transaction Memos.**

Built by [NOC Labs](https://noclabs.xyz) so institutional treasuries, token issuers, stablecoin teams, and funds can monetize idle EVM spot inventory without transferring custody, taking leverage, or issuing token loans.

---

## Core Security Guarantees

1. **Zero Custody & Zero Residual Balance:** `NOC_SafeAdapter` never holds client inventory (`0` balance before and after every fill). In `fillKyberRfq()`, taker tokens settle directly from the whitelisted RFQ executor into `safe`. In `executeAtomicRfq()` and `executeAtomicBatchRfq()`, allowances reset to `0` and all proceeds sweep back into `safe` atomically.
2. **Strictly `Operation.Call` (`0`):** `DelegateCall` is never used anywhere in the contract, so client Safe storage, owners, thresholds, and module permissions cannot be altered.
3. **Exclusive `onlySafe` Governance & 1-Block Exit (`T+0`):** Only the immutable client `safe` can enable tokens, configure Chainlink price feeds, set per-token `minFloor` balances, whitelist `approvedRfqSenders` / `approvedSettlers`, update fees/recipients, change `operator`, or pause. The partner can revoke access in a single block via Safe's native `disableModule()` with zero lockup or cooldown.
4. **On-Chain Chainlink USD Parity & Post-Fee Enforcement:** Every swap enforces Chainlink USD parity (`MAX_DEVIATION_BPS = 500` absolute hard cap, configurable lower per Safe) and optional Chainlink L2 Sequencer Uptime checks (Base/Arbitrum) on the **final post-fee Safe balance** after recipient payout, venue alpha-fee escrow, and surplus profit-share.
5. **Non-Breachable Per-Token Floors:** Per-token `minFloor` checks are enforced directly on the post-trade Safe balance (fee-on-transfer safe).
6. **3-Wallet Atomic Escrow (`V1.1`):** Partner `safe`, NOC profit-share `feeRecipient` (computed strictly on positive surplus above Chainlink oracle via `surplusShareBps`), and dedicated venue fee `alphaFeeRecipient` (pro-rata `signedAlphaFeeMaker` scaling across `80%-120%` KyberSwap PMM `amountInOffset = 4`) settle atomically in a single transaction with zero off-chain invoicing.
7. **Universal Multi-Step Atomic Batch Settlement (`V1.2`):** `executeAtomicBatchRfq()` supports up to `8` atomic steps across client-whitelisted `approvedSettlers` with a decoupled `approvalSpender` (strictly whitelisted and reset to `0` immediately after execution), natively supporting two-contract intent settlements (`LI.FI OIF`), decoupled allowance spenders (`0x AllowanceHolder`, `Permit2`), and atomic reconciliation hooks (`Arc Transaction Memos`).

---

## Venue Integration Matrix (`V1.2`)

| Venue / Protocol | Entrypoint | Approval Spender | Execution Steps | Scope Notes |
| :--- | :--- | :--- | :--- | :--- |
| **KyberSwap PMM** | `fillKyberRfq()` | Direct Safe push (`Operation.Call`) | Called by `approvedRfqSenders` (`amountInOffset = 4`, `80%-120%` scaling + pro-rata `alphaFee`) | ERC-20 pairs (`WETH/USDC/WBTC/EURC`) |
| **UniswapX** (`V2`/`V3`/`Priority`) | `executeAtomicRfq()` | `UniswapX Reactor` | Single call to `reactor.execute()` / `executeBatch()` (Direct Fill, no `reactorCallback`) | ERC-20 Direct Fill (no native ETH) |
| **LI.FI Intents (OIF)** | `executeAtomicBatchRfq()` | `OutputSettlerSimple` | `[OutputSettlerSimple.fill, InputSettler.finalise]` in 1 atomic tx | Same-chain atomic OIF fills (async cross-chain uses separate relayer) |
| **CoW Swap (`GPv2Settlement`)** | `fillKyberRfq()` *(mid-interaction)* | `GPv2Settlement` approves adapter | `GPv2Settlement` (`approvedRfqSenders`) calls `fillKyberRfq()` with `recipient = GPv2Settlement` | Compatible with `onlySolver` EOA settlement batches |
| **0x RFQ V2** | `executeAtomicBatchRfq()` | `AllowanceHolder` *(or `Permit2`)* | `[0x Settler]` (decoupled spender != call target) | Allowance immediately reset to `0` |
| **1inch LOP v4 / Fusion** | `executeAtomicBatchRfq()` | `1inch LOP` *(or `Permit2`)* | `[1inch fillOrder / fillOrderArgs]` | ERC-20 pairs |
| **Bebop / PancakeSwapX / Velora** | `executeAtomicRfq()` / `Batch` | Venue settlement contract | `[Venue settle]` | Plug-and-play via `onlySafe` settler whitelist |
| **Arc `StableFX` + Memos** | `executeAtomicBatchRfq()` | `StableFX` / DEX settler | `[Venue settle, Arc Memo]` in 1 atomic tx | Emits on-chain institutional reconciliation metadata |

---

## Atomic Settlement Flow

```mermaid
flowchart LR
    T[Whitelisted Venue / Trader] -->|1. Taker Asset| S[Partner Gnosis Safe]
    S <-->|2. Operation.Call ONLY| A[NOC_SafeAdapter V1.2]
    A -->|3. Maker Asset / Atomic Batch| T
    A -->|Pro-Rata Alpha Fee| E[Venue Escrow Wallet]
    A -->|Surplus Share Only| F[NOC Profit Share]
    S -->|4. Final Balance Check| G{Chainlink USD & minFloor OK?}
    G -->|Yes| OK[Atomic Settlement Complete]
    G -->|No| REV[Full Tx Revert - Zero Loss]
```

---

## Contract Architecture & Scope

| File | Description |
| :--- | :--- |
| [`src/NOC_SafeAdapter.sol`](src/NOC_SafeAdapter.sol) | Core non-custodial Safe module (Solidity `^0.8.24`, compiled with `0.8.28`, Cancun EVM, OpenZeppelin `v5.1.0` `EIP712` / `ReentrancyGuard` / `SafeERC20` / `Math`). |
| [`test/NOC_SafeAdapter.t.sol`](test/NOC_SafeAdapter.t.sol) | Full Foundry unit, multi-venue integration, fuzz (`1,000` runs), and security test suite (`29/29` passing) covering KyberSwap PMM, UniswapX Direct Fill, LI.FI OIF atomic batch, CoW Swap `GPv2Settlement`, 0x `AllowanceHolder`, Arc Transaction Memos, `DelegateCall` rejection, fee-on-transfer tokens, and 3-wallet escrow accounting. |
| [`script/DeploySafeAdapter.s.sol`](script/DeploySafeAdapter.s.sol) | Chain-aware Foundry deployment script with automatic Chainlink L2 Sequencer Uptime Feed wiring for Base (`8453`) and Arbitrum One (`42161`), and native L1 configuration for Arc (`5042` / `5042002`) and Monad (`143`). |

---

## Live Verified Reference Deployments & Audit Status

| Network | Chain ID | Version | Contract Address | Verification |
| :--- | :---: | :---: | :--- | :---: |
| **Arbitrum One** | `42161` | **V1.2** | [`0xDA17c557a4f66D479A5e3De6a4F1868281f72ceB`](https://arbiscan.io/address/0xDA17c557a4f66D479A5e3De6a4F1868281f72ceB) | Sourcify `exact_match` |
| **Base Mainnet** | `8453` | **V1.2** | [`0x68CDF96b13Dd7736D1b28DAEB1936ee3193266F6`](https://basescan.org/address/0x68CDF96b13Dd7736D1b28DAEB1936ee3193266F6) | Sourcify `exact_match` |
| **Monad Mainnet** | `143` | **V1.2** | [`0xF854a26ad8f55C9F3EE1237d25aD60d4EBB1044A`](https://monadvision.com/address/0xF854a26ad8f55C9F3EE1237d25aD60d4EBB1044A) | Sourcify `exact_match` |
| **Arc Testnet** | `5042002` | **V1.2** | [`0xe4E2fa6f46d2C32e79fC67C4ADD110BEAC78f265`](https://explorer.testnet.arc.io/address/0xe4e2fa6f46d2c32e79fc67c4add110beac78f265) | Blockscout `Pass - Verified` |

- **Test Suite Status:** `29/29` Foundry unit, multi-venue, and fuzz tests passing (`1,000` fuzz runs per test).
- **External Security Audit:** `NOC_SafeAdapter V1.2` is **not yet externally audited**. An external Tier-1 audit is planned prior to scaling partner TVL beyond capped pilot sub-Safes.

---

## Quick Start (Foundry)

```bash
git clone https://github.com/noclabs-xyz/noc-safe-adapter.git
cd noc-safe-adapter
forge install foundry-rs/forge-std OpenZeppelin/openzeppelin-contracts@v5.1.0 --no-git
forge test -vv
```

### Deployment Example

```bash
export CLIENT_SAFE=0x...
export OPERATOR=0x...
export FEE_RECIPIENT=0x...
export ALPHA_FEE_RECIPIENT=0x...
export MAX_DEVIATION_BPS=50

forge script script/DeploySafeAdapter.s.sol \
  --rpc-url $RPC_URL \
  --account deployer \
  --broadcast \
  --verify
```

---

## Contact & Security Disclosures

- **Website:** [https://noclabs.xyz](https://noclabs.xyz)
- **Email:** `wael@noclabs.xyz`
- **Telegram:** `@wael_bb`

Licensed under the [MIT License](LICENSE).
