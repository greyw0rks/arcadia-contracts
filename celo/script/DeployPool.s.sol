// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {ArcadiaPool}      from "../src/ArcadiaPool.sol";
import {TestUSD}          from "../src/TestUSD.sol";

/**
 * @notice Deploys ArcadiaPool — the V2 weekly pooled buy-in contract.
 *
 * Unlike QuizArcade this holds NO house funds. Every token beyond accumulated rake belongs to a
 * player-funded pot, so there is nothing to seed and no solvency check to satisfy: the pot is the
 * ceiling by construction.
 *
 * Required env vars:
 *   PRIVATE_KEY        deployer key (becomes owner unless OWNER is set)
 *   TRUSTED_SIGNER     address the backend signs weekly results with
 *
 * Optional env vars:
 *   MAINNET            1 for mainnet; refuses to run without real token addresses
 *   OWNER              defaults to deployer
 *   POOL_RAKE_BPS      default 1500 (15%, per spec §5.4). Hard-capped at 2000 by the contract
 *   CLAIM_WINDOW       seconds a published week stays claimable, default 4 weeks
 *
 *   Mainnet token addresses (required when MAINNET=1):
 *   CUSD_ADDRESS       USDm  0x765DE816845861e75A25fCA122bb6898B8B1282a  (18 dec)
 *   USDC_ADDRESS       USDC  0xcebA9300f2b948710d2653dD7B07f33A8B32118C  (6 dec)
 *   USDT_ADDRESS       USDT  0x48065fbBE25f71C9282ddf5e1cD6D6A887483D5e  (6 dec)
 *
 * Testnet (MAINNET unset / 0): deploys a mintable TestUSD and enables only that.
 *
 * Post-deploy wiring:
 *   ARCADIA_POOL_ADDRESS=<deployed>  on the backend — WITHOUT it, server/v2/entry.ts cannot verify
 *   paid entry and runs open for free. The route logs a warning in that state.
 *
 * The owner must then call openWeek(weekId, token) for the first week. weekId is YYYYWW as produced
 * by server/v2/week.ts — the two must agree or claims will be built against a week that has no pot.
 */
contract DeployPool is Script {
    function run() external returns (ArcadiaPool pool) {
        uint256 pk       = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        bool isMainnet   = vm.envOr("MAINNET", uint256(0)) == 1;

        address signer      = vm.envAddress("TRUSTED_SIGNER");
        address owner       = vm.envOr("OWNER", deployer);
        uint16  rakeBps     = uint16(vm.envOr("POOL_RAKE_BPS", uint256(1500)));
        uint64  claimWindow = uint64(vm.envOr("CLAIM_WINDOW",  uint256(4 weeks)));

        // Same guard as Deploy.s.sol, for the same reason: TRUSTED_SIGNER in .env drifted once
        // already when the live contract was rotated via setSigner and .env kept the original.
        // Here the consequence is worse than a failed settle — publishResults would revert, so a
        // whole week could not be settled at all until the signer was corrected.
        require(signer != address(0), "TRUSTED_SIGNER unset");
        require(signer != deployer,   "TRUSTED_SIGNER must not be the deployer key");

        // A rake above the contract's own cap would revert in the constructor; failing here gives a
        // readable message instead of a bare revert.
        require(rakeBps <= 2000, "POOL_RAKE_BPS exceeds the contract's 20% cap");

        // A zero claim window would make every payout unclaimable the instant it was published.
        require(claimWindow >= 1 days, "CLAIM_WINDOW must be at least a day");

        vm.startBroadcast(pk);

        pool = new ArcadiaPool(owner, signer, rakeBps, claimWindow);

        if (isMainnet) {
            address cusd = vm.envAddress("CUSD_ADDRESS");
            address usdc = vm.envAddress("USDC_ADDRESS");
            address usdt = vm.envAddress("USDT_ADDRESS");
            require(
                cusd != address(0) && usdc != address(0) && usdt != address(0),
                "mainnet: CUSD_ADDRESS, USDC_ADDRESS, USDT_ADDRESS required"
            );
            pool.enableToken(cusd, true);
            pool.enableToken(usdc, true);
            pool.enableToken(usdt, true);

            console2.log("ArcadiaPool (mainnet):", address(pool));
            console2.log("  tokens: USDm/USDC/USDT enabled");
        } else {
            TestUSD test = new TestUSD();
            pool.enableToken(address(test), true);

            console2.log("ArcadiaPool (testnet):", address(pool));
            console2.log("  TestUSD:", address(test));
        }

        vm.stopBroadcast();

        console2.log("  owner:", owner);
        console2.log("  signer:", signer);
        console2.log("  rakeBps:", rakeBps);
        console2.log("  claimWindow (s):", claimWindow);
        console2.log("");
        console2.log("Next: set ARCADIA_POOL_ADDRESS on the backend, then openWeek(YYYYWW, token).");
    }
}
