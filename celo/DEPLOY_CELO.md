# Arcadia — Celo Contract Deployment (mainnet)

Deploys `src/QuizArcade.sol` to **Celo mainnet** (chain id `42220`) with Foundry. The contract stakes
**cUSD** (ERC20, 18 decimals) and settles on a backend EIP-712 signature. Run everything from this
folder.

> ⚠️ Real-funds deployment. Use a fresh, dedicated deployer key and keep it **separate** from the
> trusted-signer key.

---

## 0. Prerequisites

- **Foundry** — `curl -L https://foundry.paradigm.xyz | bash && foundryup`
- A funded **Celo mainnet** account: **CELO** for gas + **cUSD** to seed the treasury

```bash
forge install        # if lib/ is missing
forge build
forge test
```

---

## 1. Set deploy env vars

```bash
export PRIVATE_KEY=0x<deployer-key>             # also becomes owner + feeRecipient unless overridden
export TRUSTED_SIGNER=0x<celo-signer-address>   # the ADDRESS of SETTLEMENT_SIGNER_PRIVATE_KEY (backend)
export MAINNET=1                                 # refuses to deploy a fake TestUSD
export CUSD_ADDRESS=0x765DE816845861e75A25fCA122bb6898B8B1282a   # REQUIRED on mainnet: real cUSD
# optional: MAX_STAKE (default 5e18 = $5), RAKE_BPS (300), MAX_ROUNDS_CAP (20), SESSION_TTL (3600)
export TREASURY_FUND=2000000000000000000000     # e.g. seed 2000 cUSD (see sizing below)
```

---

## 2. Deploy + seed the treasury

```bash
forge script script/Deploy.s.sol:Deploy \
  --rpc-url https://forno.celo.org \
  --broadcast --verify
```

Record from the console output:
- `QuizArcade deployed at:` → `NEXT_PUBLIC_ARCADE_ADDRESS`
- `stake token (cUSD):` → confirm it equals the real cUSD address above

---

## 3. Treasury sizing

The house locks a **reserve** per session = `effectiveStake × 0.1 × maxRounds`. With bet-scaled
rounds, a max-bet session is **10 rounds** → reserve = `effectiveStake × 1.0` and a **2.0x** payout
ceiling. Each $5 session can lock up to ~$4.85 of reserve and pay out up to ~$9.70. If free treasury
can't cover a new session's reserve, `startSession` reverts `Insolvent`. Top up anytime: approve the
arcade for cUSD, then call `fundTreasury(amount)`. Withdraw only **free** (unreserved) treasury via
`withdrawFree`.

---

## 4. Wire up the rest

- **Backend** (`arcadia-backend`): set `SETTLEMENT_SIGNER_PRIVATE_KEY` (its address must equal the
  on-chain `trustedSigner` / `TRUSTED_SIGNER` above) and `NEXT_PUBLIC_ARCADE_ADDRESS`.
- **Frontend** (`arcadia-frontend`): set the same `NEXT_PUBLIC_ARCADE_ADDRESS` + `NEXT_PUBLIC_CELO_NETWORK=mainnet`.
- **Stress test** (`arcadia-stresstest`): set `ARCADE_ADDRESS`, `CELO_CHAIN_ID=42220`, and the
  matching `CELO_SIGNER_PRIVATE_KEY`, then `npm run selftest`.

> `NEXT_PUBLIC_CELO_NETWORK=mainnet` is load-bearing: it selects chain id `42220`, baked into the
> EIP-712 signing domain. A mismatch makes every `settle()` revert `BadSignature`. Likewise a signer
> mismatch reverts `BadSignature`.

---

## 5. Verification checklist

- [ ] `forge test` green.
- [ ] Contract deployed + verified on Celoscan; address recorded as `NEXT_PUBLIC_ARCADE_ADDRESS`.
- [ ] `trustedSigner` equals the backend Celo signer address.
- [ ] Treasury seeded; `freeTreasury()` covers expected concurrency.
- [ ] A test `startSession` → backend-signed `settle` round-trips on mainnet.
