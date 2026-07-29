# Arcadia — Contracts

The on-chain half of [Arcadia](https://github.com/greyw0rks/Arcadia-backend), a skill-based quiz
arcade on Celo.

| Folder | Chain | Stack | Contract |
|---|---|---|---|
| `celo/` | Celo mainnet (42220) · Sepolia testnet (11142220) | Foundry / Solidity ^0.8.24 | `src/QuizArcade.sol` |

House-treasury model: a player locks a stake, the backend signs the final multiplier, and `settle`
pays `effectiveStake × multiplier` — reserved up front from the session's own `maxRounds` so the
house cannot go insolvent. Unsettled sessions are refundable via `cancelExpired` after the TTL.

## Deployed

| | |
|---|---|
| **Mainnet** | [`0xFb2F048B9A088D6ef0Cf3413B90F4Cef76D0eb49`](https://celoscan.io/address/0xFb2F048B9A088D6ef0Cf3413B90F4Cef76D0eb49) |
| **Trusted signer** | `0x350FA35efe85Bfce23Bdc090fF9dF0686fdab26b` |
| **Rake** | 300 bps · **TTL** 3600s |
| **Tokens** | USDm `0x765DE81…1282a` · USDC `0xcebA930…118cC` (6dp) · USDT `0x48065fb…83D5e` (6dp) |

## Source files

- **`src/QuizArcade.sol`** — the production contract. Multi-token, EIP-712 domain version `"2"`.
- **`src/QuizArcadeV2.sol`** — an **earlier draft** despite the name; single global `maxStake`. Not
  deployed. Don't build on it.
- **`src/TestUSD.sol`** — testnet faucet token with an open `mint()`.

### v2 hardening

Each of these fixes something that actually bit:

- **Per-token `maxStake`** — one global cap across 6-decimal USDC and 18-decimal USDm meant one of
  them was wrong by twelve orders of magnitude.
- **`token` in the EIP-712 `Settlement` typehash** — kills cross-token signature replay. Domain
  version bumped to `"2"`, so v1 signatures can never validate here.
- **Payout reserved from the session's committed `maxRounds`**, not the global cap — solvency without
  over-reserving short sessions.
- **`emergencyWithdraw` preserves `lockedForSessions`** — in v1 an emergency drain stranded players
  who hadn't settled yet; now they can still cancel and recover.
- **CELO blocked in `enableToken`** — Celo's token duality puts the CELO ERC-20 and the native asset
  at one address, so `balanceOf` would count native balance and inflate the solvency check.
- **`batchCancelExpired`** — clear many stale sessions in one transaction.

## Test and deploy

```bash
cd celo
forge build && forge test
```

Deployment: **[`celo/DEPLOY_CELO.md`](./celo/DEPLOY_CELO.md)**.

> **`forge` auto-loads `.env` from the project root and shell variables do NOT override it.** Deploying
> to a testnet therefore requires every mainnet key to be explicitly shadowed in the testnet env
> file, or values leak across and you get a hybrid config. Set `MAINNET=0` — not `false`; the script
> parses it as a uint.

The trusted signer set via `setSigner` MUST match the backend's signer key, or every settlement
reverts with `BadSignature`.

CI runs `forge build` and `forge test` on every push and PR.

---

**Proprietary.** Copyright © 2024–2026 greyw0rks. All rights reserved.
