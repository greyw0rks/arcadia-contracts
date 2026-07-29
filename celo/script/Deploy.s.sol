// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20}           from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {QuizArcade}       from "../src/QuizArcade.sol";
import {TestUSD}          from "../src/TestUSD.sol";

/**
 * @notice Deploys QuizArcade v2 on Celo (mainnet or testnet) and configures it for
 *         multi-token operation (USDm / USDC / USDT).
 *
 * Required env vars:
 *   PRIVATE_KEY        deployer key (becomes owner unless OWNER is set)
 *   TRUSTED_SIGNER     address the backend uses to sign settlements
 *
 * Optional env vars:
 *   MAINNET            set to 1 for mainnet; refuses to run without real token addresses
 *   OWNER              defaults to deployer
 *   RAKE_BPS           basis points (e.g. 300 = 3%), default 300
 *   MAX_ROUNDS_CAP     default 20
 *   SESSION_TTL        seconds, default 3600 (1 hour)
 *
 *   Mainnet token addresses (all required when MAINNET=1):
 *   CUSD_ADDRESS       USDm  0x765DE816845861e75A25fCA122bb6898B8B1282a  (18 dec)
 *   USDC_ADDRESS       USDC  0xcebA9300f2b948710d2653dD7B07f33A8B32118C  (6 dec)
 *   USDT_ADDRESS       USDT  0x48065fbBE25f71C9282ddf5e1cD6D6A887483D5e  (6 dec)
 *
 *   Per-token stake caps (in token base units). Defaults match MAX_STAKE in the backend's
 *   server/difficulty.ts — keep the two in step or the contract will accept stakes the app
 *   never offers:
 *   CUSD_MAX_STAKE     default 1e18  ($1 for 18-dec USDm)
 *   USDC_MAX_STAKE     default 1e6   ($1 for 6-dec USDC)
 *   USDT_MAX_STAKE     default 1e6   ($1 for 6-dec USDT)
 *
 *   TREASURY_FUND      amount of USDm (base units) to seed into the payout pool; 0 to skip
 *
 * Testnet (MAINNET unset / 0):
 *   A single mintable TestUSD is deployed in place of real tokens.
 *   Only that token is enabled and optionally funded.
 *
 * Post-deploy wiring:
 *   Set NEXT_PUBLIC_ARCADE_ADDRESS=<deployed_addr> in Vercel arcadia-celo project.
 *   Set ARCADE_ADDRESS=<deployed_addr> (or NEXT_PUBLIC_ARCADE_ADDRESS) in Railway.
 */
contract Deploy is Script {
    function run() external returns (QuizArcade arcade) {
        uint256 pk       = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        bool isMainnet   = vm.envOr("MAINNET", uint256(0)) == 1;

        address signer       = vm.envAddress("TRUSTED_SIGNER");
        address owner        = vm.envOr("OWNER", deployer);
        uint16  rakeBps      = uint16(vm.envOr("RAKE_BPS",       uint256(300)));
        uint8   maxRoundsCap = uint8( vm.envOr("MAX_ROUNDS_CAP", uint256(20)));
        uint64  sessionTtl   = uint64(vm.envOr("SESSION_TTL",    uint256(3600)));
        uint256 fundAmount   = vm.envOr("TREASURY_FUND",         uint256(0));

        // The signer is only ever correct if it matches the key the backend actually signs
        // with. TRUSTED_SIGNER in .env drifted once already: the live contract was rotated
        // via setSigner after deploy, and .env kept recording the original address. A
        // redeploy from that stale value would have baked in a signer the backend does not
        // hold, and every settle() would revert with BadSignature.
        require(signer != address(0), "TRUSTED_SIGNER unset");
        require(signer != deployer,   "TRUSTED_SIGNER must not be the deployer key");

        vm.startBroadcast(pk);

        // ── 1. Deploy v2 contract ─────────────────────────────────────────────
        // v2 constructor: (owner, signer, rakeBps, maxRoundsCap, sessionTtl).
        // No feeRecipient (rake goes to freeTreasury), no per-token args (set via enableToken).
        arcade = new QuizArcade(owner, signer, rakeBps, maxRoundsCap, sessionTtl);

        // ── 2. Enable tokens and set per-token stake caps ─────────────────────
        if (isMainnet) {
            address cusd = vm.envAddress("CUSD_ADDRESS");
            address usdc = vm.envAddress("USDC_ADDRESS");
            address usdt = vm.envAddress("USDT_ADDRESS");
            require(
                cusd != address(0) && usdc != address(0) && usdt != address(0),
                "mainnet: CUSD_ADDRESS, USDC_ADDRESS, USDT_ADDRESS required"
            );

            // Defaults mirror MAX_STAKE in the backend's server/difficulty.ts ($1). They were
            // 5e18/5e6 here, which is how the live mainnet contract ended up allowing $5 while
            // the app only ever offers $1 — the app is stricter, so it is a consistency gap
            // rather than a drain, but a direct contract call could still stake five times the
            // intended maximum. Keep these two in step.
            uint256 cusdMax = vm.envOr("CUSD_MAX_STAKE", uint256(1e18));
            uint256 usdcMax = vm.envOr("USDC_MAX_STAKE", uint256(1e6));
            uint256 usdtMax = vm.envOr("USDT_MAX_STAKE", uint256(1e6));

            // setMaxStake before enableToken so the cap is live when the first session can start.
            arcade.setMaxStake(cusd, cusdMax);
            arcade.enableToken(cusd, true);

            arcade.setMaxStake(usdc, usdcMax);
            arcade.enableToken(usdc, true);

            arcade.setMaxStake(usdt, usdtMax);
            arcade.enableToken(usdt, true);

            // Seed the payout pool with USDm from the deployer wallet.
            if (fundAmount > 0) {
                IERC20(cusd).approve(address(arcade), fundAmount);
                arcade.fundPool(cusd, fundAmount);
            }

            console2.log("USDm  enabled, maxStake:", cusdMax);
            console2.log("USDC  enabled, maxStake:", usdcMax);
            console2.log("USDT  enabled, maxStake:", usdtMax);
            if (fundAmount > 0) console2.log("Pool seeded (USDm):", fundAmount);
        } else {
            // Testnet: deploy a mintable TestUSD stand-in.
            uint256 cusdMax = vm.envOr("CUSD_MAX_STAKE", uint256(1e18));
            TestUSD testToken = new TestUSD();
            testToken.mint(deployer, 1_000_000 ether);

            arcade.setMaxStake(address(testToken), cusdMax);
            arcade.enableToken(address(testToken), true);

            if (fundAmount > 0) {
                testToken.approve(address(arcade), fundAmount);
                arcade.fundPool(address(testToken), fundAmount);
                console2.log("Testnet pool seeded:", fundAmount);
            }

            console2.log("TestUSD deployed at:", address(testToken));
        }

        vm.stopBroadcast();

        console2.log("QuizArcade v2 at:  ", address(arcade));
        console2.log("owner:             ", owner);
        console2.log("trustedSigner:     ", signer);
        console2.log("rakeBps:           ", rakeBps);
        console2.log("maxRoundsCap:      ", maxRoundsCap);
        console2.log("sessionTtl:        ", sessionTtl);
    }
}
