# Arcadia — Contracts (shared)

The on-chain half of Arcadia, shared by the frontend, backend, and stress test.

| Folder | Chain | Stack | Contract | Deploy guide |
|---|---|---|---|---|
| `celo/` | Celo mainnet (42220) | Foundry / Solidity | `src/QuizArcade.sol` (cUSD ERC20 staking, EIP-712 settle) | [`celo/DEPLOY_CELO.md`](./celo/DEPLOY_CELO.md) |
| `stacks/` | Stacks mainnet | Clarinet / Clarity | `contracts/quiz-arcade.clar` (native STX staking, secp256k1 settle) | [`stacks/DEPLOY_STACKS.md`](./stacks/DEPLOY_STACKS.md) |

Both implement the same house-treasury model: a player stakes (≤ $5), the backend signs the final
multiplier, and `settle`/`settle` pays `effectiveStake × multiplier` (capped by a reserve so the
house can't go insolvent). After TTL, `cancelExpired`/`cancel-expired` refunds the stake.

## Test

```bash
cd celo   && forge test          # Foundry
cd stacks && npm install && npm test   # Clarinet simnet (vitest)
```

## Deploy

- Celo: **[`celo/DEPLOY_CELO.md`](./celo/DEPLOY_CELO.md)**
- Stacks: **[`stacks/DEPLOY_STACKS.md`](./stacks/DEPLOY_STACKS.md)**

The trusted signer set on each contract (`setSigner` / `set-signer-pubkey`) MUST match the backend's
signer keys, or every settlement reverts (`BadSignature` / `ERR-BAD-SIGNATURE u108`).
