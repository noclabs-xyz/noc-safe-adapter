# NOC_SafeAdapter (V1.1 — 3-Wallet Atomic Escrow)

[![Foundry CI](https://github.com/noclabs-xyz/noc-safe-adapter/actions/workflows/ci.yml/badge.svg)](https://github.com/noclabs-xyz/noc-safe-adapter/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-emerald.svg)](LICENSE)

**Non-custodial, zero-deposit Gnosis Safe execution module enabling atomic Spot RFQ market making directly from a partner-owned Safe Smart Account.**

Built by [NOC Labs](https://noclabs.xyz) so institutional treasuries, token issuers, stablecoin teams, and funds can monetize idle EVM spot inventory across whitelisted RFQ venues (KyberSwap PMM, UniswapX, LI.FI, and compatible intent routers) without transferring custody, taking leverage, or issuing token loans.

---

## Core Security Guarantees

1. **Zero Custody & Zero Residual Balance:** `NOC_SafeAdapter` never holds client inventory (`0` balance before and after every fill). In `fillKyberRfq()`, taker tokens settle directly from the whitelisted RFQ executor into `safe`. In `executeAtomicRfq()`, approvals reset to `0` and proceeds sweep back to `safe` atomically.
2. **Strictly `Operation.Call` (`0`):** `DelegateCall` is never used anywhere in the contract, so client Safe storage, owners, thresholds, and module permissions cannot be altered.
3. **Exclusive `onlySafe` Governance & 1-Block Exit (`T+0`):** Only the immutable client `safe` can enable tokens, configure Chainlink price feeds, set per-token `minFloor` balances, whitelist `approvedRfqSenders` / `approvedSettlers`, update fees/recipients, change `operator`, or pause. The partner can revoke access in a single block via Safe's native `disableModule()` with zero lockup or cooldown.
4. **On-Chain Chainlink USD Parity & Post-Fee Enforcement:** Every swap enforces Chainlink USD parity (`MAX_DEVIATION_BPS = 500` absolute hard cap, configurable lower per Safe) and optional Chainlink L2 Sequencer Uptime checks (Base/Arbitrum) on the **final post-fee Safe balance** after recipient payout, venue alpha-fee escrow, and surplus profit-share.
5. **Non-Breachable Per-Token Floors:** Per-token `minFloor` checks are enforced directly on the post-trade Safe balance (fee-on-transfer safe).
6. **3-Wallet Atomic Escrow (`V1.1`):** Partner `safe`, NOC profit-share `feeRecipient` (computed strictly on positive surplus above Chainlink oracle via `surplusShareBps`), and dedicated venue fee `alphaFeeRecipient` (pro-rata `signedAlphaFeeMaker` scaling across `80%–120%` KyberSwap PMM `amountInOffset = 4`) settle atomically in a single transaction with zero off-chain invoicing.

---

## Atomic Settlement Flow

```mermaid
flowchart LR
    T[Whitelisted Venue / Trader] -->|1. Taker Asset| S[Partner Gnosis Safe]
    S <-->|2. Operation.Call ONLY| A[NOC_SafeAdapter V1.1]
    A -->|3. Maker Asset| T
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
| [`test/NOC_SafeAdapter.t.sol`](test/NOC_SafeAdapter.t.sol) | Full Foundry unit, fuzz (`1,000` runs), and invariant (`256` runs, depth `64`) test suite covering oracle bounds, `DelegateCall` rejection, fee-on-transfer tokens, `80%–120%` scaling, replay protection, and 3-wallet escrow accounting. |
| [`script/DeploySafeAdapter.s.sol`](script/DeploySafeAdapter.s.sol) | Chain-aware Foundry deployment script with automatic Chainlink L2 Sequencer Uptime Feed wiring for Base (`8453`) and Arbitrum One (`42161`). |

---

## Deployments & Audit Status

- **Monad Mainnet (`143`) — V1 Reference Deployment (Verified `exact_match`):**  
  [`0xe4E2fa6f46d2C32e79fC67C4ADD110BEAC78f265`](https://monadvision.com/address/0xe4E2fa6f46d2C32e79fC67C4ADD110BEAC78f265)
- **V1.1 Status:** Code-complete and verified across the full Foundry unit, fuzz, and invariant suite (`23/23` tests passing).
- **External Security Audit:** `NOC_SafeAdapter V1.1` is **not yet externally audited**. An external Tier-1 audit is planned prior to scaling partner TVL beyond capped pilot sub-Safes.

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
