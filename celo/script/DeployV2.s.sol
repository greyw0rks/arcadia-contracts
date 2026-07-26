// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {QuizArcadeV2} from "../src/QuizArcadeV2.sol";

/// @notice Deploys QuizArcade v2 (multi-token) to Celo mainnet or Base mainnet.
///
/// Required env vars:
///   PRIVATE_KEY       deployer key (becomes owner)
///   TRUSTED_SIGNER    address of the backend settlement signer
///
/// Optional env vars:
///   MAINNET           set to 1 (required for mainnet guard)
///   MAX_STAKE         per-session cap in token base units
///                       Celo cUSD: 1000000000000000000   (1e18, 18-dec)
///                       Base USDC: 1000000                (1e6,  6-dec)
///   RAKE_BPS          defaults to 300 (3%)
///   MAX_ROUNDS_CAP    defaults to 20
///   SESSION_TTL       seconds, defaults to 3600
///
///   Celo token whitelist (set to 1 to enable each):
///   ENABLE_CUSD       (cUSD  0x765DE816845861e75A25fCA122bb6898B8B1282a)
///   ENABLE_USDC_CELO  (USDC  0xcebA9300f2b948710d2653dD7B07f33A8B32118C)
///   ENABLE_USDT_CELO  (USDT  0x48065fbBE25f71C9282ddf5e1cD6D6A887483D5e)
///
///   Base token whitelist:
///   ENABLE_USDC_BASE  (USDC  0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913)
///
///   Treasury seeding (optional — can be done later with cast):
///   FUND_TOKEN        token address to fund on deploy
///   FUND_AMOUNT       amount in token base units
contract DeployV2 is Script {
    // Celo mainnet token addresses
    address constant CUSD       = 0x765DE816845861e75A25fCA122bb6898B8B1282a;
    address constant USDC_CELO  = 0xcebA9300f2b948710d2653dD7B07f33A8B32118C;
    address constant USDT_CELO  = 0x48065fbBE25f71C9282ddf5e1cD6D6A887483D5e;
    // Base mainnet token addresses
    address constant USDC_BASE  = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

    function run() external returns (QuizArcadeV2 arcade) {
        uint256 pk      = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        bool isMainnet  = vm.envOr("MAINNET", uint256(0)) == 1;
        require(isMainnet, "set MAINNET=1 for a live deploy");

        address signer       = vm.envAddress("TRUSTED_SIGNER");
        uint256 maxStake     = vm.envOr("MAX_STAKE",      uint256(1 ether));
        uint16  rakeBps      = uint16(vm.envOr("RAKE_BPS",       uint256(300)));
        uint8   maxRoundsCap = uint8(vm.envOr("MAX_ROUNDS_CAP",  uint256(20)));
        uint64  sessionTtl   = uint64(vm.envOr("SESSION_TTL",    uint256(3600)));

        // Token enable flags
        bool enableCusd      = vm.envOr("ENABLE_CUSD",      uint256(0)) == 1;
        bool enableUsdcCelo  = vm.envOr("ENABLE_USDC_CELO", uint256(0)) == 1;
        bool enableUsdtCelo  = vm.envOr("ENABLE_USDT_CELO", uint256(0)) == 1;
        bool enableUsdcBase  = vm.envOr("ENABLE_USDC_BASE", uint256(0)) == 1;

        // Optional treasury seed
        address fundToken  = vm.envOr("FUND_TOKEN",  address(0));
        uint256 fundAmount = vm.envOr("FUND_AMOUNT", uint256(0));

        vm.startBroadcast(pk);

        arcade = new QuizArcadeV2(deployer, signer, maxStake, rakeBps, maxRoundsCap, sessionTtl);

        if (enableCusd)     arcade.enableToken(CUSD,      true);
        if (enableUsdcCelo) arcade.enableToken(USDC_CELO, true);
        if (enableUsdtCelo) arcade.enableToken(USDT_CELO, true);
        if (enableUsdcBase) arcade.enableToken(USDC_BASE, true);

        if (fundToken != address(0) && fundAmount > 0) {
            IERC20(fundToken).approve(address(arcade), fundAmount);
            arcade.fundPool(fundToken, fundAmount);
        }

        vm.stopBroadcast();

        console2.log("QuizArcadeV2 deployed at:", address(arcade));
        console2.log("owner:                   ", deployer);
        console2.log("trustedSigner:           ", signer);
        console2.log("maxStake:                ", maxStake);
        console2.log("rakeBps:                 ", rakeBps);
        console2.log("maxRoundsCap:            ", maxRoundsCap);
        console2.log("sessionTtl:              ", sessionTtl);
        if (fundAmount > 0) {
            console2.log("poolFunded (token):      ", fundToken);
            console2.log("poolFunded (amount):     ", fundAmount);
        }
    }
}
