// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {QuizArcade} from "../src/QuizArcade.sol";
import {MockERC20} from "./MockERC20.sol";

contract QuizArcadeTest is Test {
    // v2 typehash includes the token address to prevent cross-token replay.
    bytes32 internal constant SETTLEMENT_TYPEHASH =
        keccak256("Settlement(bytes32 sessionId,uint256 multiplierBp,address token)");

    QuizArcade internal arcade;
    MockERC20  internal token;
    MockERC20  internal token2; // second token for cross-token replay test

    uint256 internal signerPk = 0xA11CE;
    address internal signer;
    address internal owner  = makeAddr("owner");
    address internal player = makeAddr("player");

    uint16 internal constant RAKE_BPS      = 300;  // 3%
    uint8  internal constant MAX_ROUNDS_CAP = 20;
    uint64 internal constant TTL            = 1 hours;
    uint256 internal constant MAX_STAKE     = 5e18; // $5 (18-dec token)

    uint256 internal constant TREASURY = 1_000e18;
    uint256 internal constant STAKE    = 5e18;      // at the cap
    uint8   internal constant ROUNDS   = 5;

    // Derived for STAKE=5e18, ROUNDS=5, RAKE=3%:
    //   rake            = 0.15e18
    //   effectiveStake  = 4.85e18
    //   maxMult         = 10_000 + 1_000 * 5 = 15_000
    //   reserve         = 4.85e18 * 15_000 / 10_000 = 7.275e18
    uint256 internal constant EFFECTIVE = 4.85e18;
    uint256 internal constant RESERVE   = 7.275e18;

    bytes32 internal constant SID  = keccak256("session-1");
    bytes32 internal constant SID2 = keccak256("session-2");

    // ── Setup ─────────────────────────────────────────────────────────────────

    function setUp() public {
        signer = vm.addr(signerPk);
        token  = new MockERC20();
        token2 = new MockERC20();

        // v2 constructor: (owner, signer, rakeBps, maxRoundsCap, sessionTtl)
        arcade = new QuizArcade(owner, signer, RAKE_BPS, MAX_ROUNDS_CAP, TTL);

        // Owner enables the token and sets the stake cap.
        vm.startPrank(owner);
        arcade.setMaxStake(address(token), MAX_STAKE);
        arcade.enableToken(address(token), true);

        // Seed the payout pool.
        token.mint(owner, TREASURY);
        token.approve(address(arcade), TREASURY);
        arcade.fundPool(address(token), TREASURY);
        vm.stopPrank();

        // Give the player exactly one session's worth of tokens.
        token.mint(player, STAKE);
        vm.prank(player);
        token.approve(address(arcade), type(uint256).max);
    }

    // ── Helpers ───────────────────────────────────────────────────────────────

    function _domainSeparator() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256(
                    "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
                ),
                keccak256(bytes("QuizArcade")),
                keccak256(bytes("2")),
                block.chainid,
                address(arcade)
            )
        );
    }

    function _sign(uint256 pk, bytes32 sessionId, uint256 multiplierBp, address tok)
        internal view returns (bytes memory)
    {
        bytes32 structHash = keccak256(
            abi.encode(SETTLEMENT_TYPEHASH, sessionId, multiplierBp, tok)
        );
        bytes32 digest = MessageHashUtils.toTypedDataHash(_domainSeparator(), structHash);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    // Shorthand: start a standard session for `player` on `token` with SID.
    function _start() internal {
        vm.prank(player);
        arcade.startSession(SID, address(token), STAKE, ROUNDS);
    }

    function _assertSolvent() internal view {
        assertGe(
            token.balanceOf(address(arcade)),
            arcade.lockedForSessions(address(token)),
            "insolvent"
        );
    }

    // ── Token whitelist ───────────────────────────────────────────────────────

    function test_EnableToken() public {
        MockERC20 tok3 = new MockERC20();
        assertFalse(arcade.tokenEnabled(address(tok3)));

        vm.startPrank(owner);
        arcade.setMaxStake(address(tok3), 1e18);
        arcade.enableToken(address(tok3), true);
        vm.stopPrank();

        assertTrue(arcade.tokenEnabled(address(tok3)));
        assertEq(arcade.maxStake(address(tok3)), 1e18);
    }

    function test_DisableToken() public {
        vm.prank(owner);
        arcade.enableToken(address(token), false);

        assertFalse(arcade.tokenEnabled(address(token)));
        // Can no longer start a session.
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(QuizArcade.TokenNotEnabled.selector, address(token)));
        arcade.startSession(SID, address(token), STAKE, ROUNDS);
    }

    function test_EnableToken_RevertCELO() public {
        address celoErc20 = 0x471EcE3750Da237f93B8E339c536989b8978a438;
        vm.prank(owner);
        vm.expectRevert(QuizArcade.CELONotAllowed.selector);
        arcade.enableToken(celoErc20, true);
    }

    function test_EnableToken_OnlyOwner() public {
        vm.prank(player);
        vm.expectRevert();
        arcade.enableToken(address(token2), true);
    }

    function test_SetMaxStake_OnlyOwner() public {
        vm.prank(player);
        vm.expectRevert();
        arcade.setMaxStake(address(token), 1e18);
    }

    function test_FundPool_RevertsOnDisabledToken() public {
        vm.expectRevert(abi.encodeWithSelector(QuizArcade.TokenNotEnabled.selector, address(token2)));
        arcade.fundPool(address(token2), 1e18);
    }

    // ── startSession ──────────────────────────────────────────────────────────

    function test_StartSession_LocksReserveAndTakesRake() public {
        uint256 poolBefore = arcade.payoutPool(address(token));
        _start();

        // v2: rake goes to freeTreasury[token], not to an external feeRecipient.
        assertEq(arcade.freeTreasury(address(token)), 0.15e18, "rake to freeTreasury");
        assertEq(arcade.lockedForSessions(address(token)), RESERVE, "reserve locked");

        QuizArcade.Session memory s = arcade.getSession(SID);
        assertEq(s.player,         player);
        assertEq(s.token,          address(token));
        assertEq(s.effectiveStake, EFFECTIVE);
        assertEq(s.reserve,        RESERVE);
        assertEq(s.maxRounds,      ROUNDS);
        assertFalse(s.settled);

        // Payout pool change: house received effectiveStake but locked reserve.
        // pool = balance - freeTreasury - locked = (TREASURY+STAKE) - rake - RESERVE
        //      = TREASURY + EFFECTIVE - RESERVE
        assertEq(arcade.payoutPool(address(token)), poolBefore + EFFECTIVE - RESERVE, "pool down by net cost");
        _assertSolvent();
    }

    function test_StartSession_RevertOnReusedId() public {
        _start();
        token.mint(player, STAKE);
        vm.prank(player);
        vm.expectRevert(QuizArcade.SessionExists.selector);
        arcade.startSession(SID, address(token), STAKE, ROUNDS);
    }

    function test_StartSession_RevertOnZeroStake() public {
        vm.prank(player);
        vm.expectRevert(QuizArcade.ZeroStake.selector);
        arcade.startSession(SID, address(token), 0, ROUNDS);
    }

    function test_StartSession_RevertOnBadRounds() public {
        vm.prank(player);
        vm.expectRevert(
            abi.encodeWithSelector(QuizArcade.InvalidMaxRounds.selector, MAX_ROUNDS_CAP + 1, MAX_ROUNDS_CAP)
        );
        arcade.startSession(SID, address(token), STAKE, MAX_ROUNDS_CAP + 1);
    }

    function test_StartSession_RevertOnStakeTooHigh() public {
        vm.prank(player);
        vm.expectRevert(
            abi.encodeWithSelector(QuizArcade.StakeTooHigh.selector, MAX_STAKE + 1, MAX_STAKE)
        );
        arcade.startSession(SID, address(token), MAX_STAKE + 1, ROUNDS);
    }

    function test_StartSession_RevertWhenInsolvent() public {
        // A fresh arcade with no payout pool cannot cover the reserve.
        QuizArcade poor = new QuizArcade(owner, signer, RAKE_BPS, MAX_ROUNDS_CAP, TTL);
        vm.startPrank(owner);
        poor.setMaxStake(address(token), MAX_STAKE);
        poor.enableToken(address(token), true);
        vm.stopPrank();

        token.mint(player, STAKE);
        vm.startPrank(player);
        token.approve(address(poor), STAKE);
        // The required reserve exceeds available pool.
        vm.expectRevert();
        poor.startSession(SID, address(token), STAKE, ROUNDS);
        vm.stopPrank();
    }

    function test_StartSession_RevertDisabledToken() public {
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(QuizArcade.TokenNotEnabled.selector, address(token2)));
        arcade.startSession(SID, address(token2), STAKE, ROUNDS);
    }

    function test_StartSession_RevertWhenPaused() public {
        vm.prank(owner);
        arcade.pause();
        vm.prank(player);
        vm.expectRevert();
        arcade.startSession(SID, address(token), STAKE, ROUNDS);
    }

    // ── settle ────────────────────────────────────────────────────────────────

    function test_Settle_FullWin() public {
        _start();
        uint256 mul = 15_000; // max for 5 rounds
        bytes memory sig = _sign(signerPk, SID, mul, address(token));

        arcade.settle(SID, mul, sig);

        // payout = 4.85e18 * 15_000 / 10_000 = 7.275e18
        assertEq(token.balanceOf(player), 7.275e18, "win payout");
        assertEq(arcade.lockedForSessions(address(token)), 0, "unlocked");
        assertTrue(arcade.getSession(SID).settled);
        _assertSolvent();
    }

    function test_Settle_LossBelowOne() public {
        _start();
        uint256 mul = 5_000; // 0.5x
        bytes memory sig = _sign(signerPk, SID, mul, address(token));

        arcade.settle(SID, mul, sig);

        // payout = 4.85e18 * 5_000 / 10_000 = 2.425e18
        assertEq(token.balanceOf(player), 2.425e18, "loss payout");
        _assertSolvent();
    }

    function test_Settle_FloorAtZero() public {
        _start();
        bytes memory sig = _sign(signerPk, SID, 0, address(token));
        arcade.settle(SID, 0, sig);

        assertEq(token.balanceOf(player), 0, "zero payout");
        assertEq(arcade.lockedForSessions(address(token)), 0);
        _assertSolvent();
    }

    function test_Settle_ClampsAboveMax() public {
        _start();
        uint256 absurd = 999_999;
        bytes memory sig = _sign(signerPk, SID, absurd, address(token));
        arcade.settle(SID, absurd, sig);

        // Clamped to 15_000 => 7.275e18
        assertEq(token.balanceOf(player), 7.275e18, "clamped to max win");
        _assertSolvent();
    }

    function test_Settle_RevertBadSigner() public {
        _start();
        bytes memory sig = _sign(0xB0B, SID, 12_000, address(token));
        vm.expectRevert(QuizArcade.BadSignature.selector);
        arcade.settle(SID, 12_000, sig);
    }

    function test_Settle_RevertTamperedMultiplier() public {
        _start();
        bytes memory sig = _sign(signerPk, SID, 11_000, address(token));
        vm.expectRevert(QuizArcade.BadSignature.selector);
        arcade.settle(SID, 15_000, sig);
    }

    function test_Settle_RevertDoubleSettle() public {
        _start();
        bytes memory sig = _sign(signerPk, SID, 12_000, address(token));
        arcade.settle(SID, 12_000, sig);
        vm.expectRevert(QuizArcade.AlreadySettled.selector);
        arcade.settle(SID, 12_000, sig);
    }

    function test_Settle_RevertUnknownSession() public {
        bytes memory sig = _sign(signerPk, SID, 12_000, address(token));
        vm.expectRevert(QuizArcade.UnknownSession.selector);
        arcade.settle(SID, 12_000, sig);
    }

    // ── Cross-token replay ────────────────────────────────────────────────────

    function test_CrossTokenReplay_SignatureForToken1FailsOnToken2() public {
        // Enable token2 with its own payout pool.
        vm.startPrank(owner);
        arcade.setMaxStake(address(token2), MAX_STAKE);
        arcade.enableToken(address(token2), true);
        token2.mint(owner, TREASURY);
        token2.approve(address(arcade), TREASURY);
        arcade.fundPool(address(token2), TREASURY);
        vm.stopPrank();

        // Start two sessions: SID on token, SID2 on token2.
        vm.prank(player);
        token2.mint(player, STAKE);
        vm.prank(player);
        token2.approve(address(arcade), type(uint256).max);

        vm.prank(player);
        arcade.startSession(SID, address(token), STAKE, ROUNDS);
        vm.prank(player);
        arcade.startSession(SID2, address(token2), STAKE, ROUNDS);

        // Sign for SID on token — then try to use the same signature to settle SID2 on token2.
        bytes memory sig = _sign(signerPk, SID2, 12_000, address(token)); // wrong token in message
        vm.expectRevert(QuizArcade.BadSignature.selector);
        arcade.settle(SID2, 12_000, sig);
    }

    // ── cancelExpired ─────────────────────────────────────────────────────────

    function test_CancelExpired_RefundsEffectiveStake() public {
        _start();
        vm.warp(block.timestamp + TTL + 1);
        arcade.cancelExpired(SID);

        assertEq(token.balanceOf(player), EFFECTIVE, "refund effectiveStake at 1.0x");
        assertEq(arcade.lockedForSessions(address(token)), 0, "unlocked");
        assertTrue(arcade.getSession(SID).settled);
        _assertSolvent();
    }

    function test_CancelExpired_RevertNotExpired() public {
        _start();
        vm.expectRevert(QuizArcade.NotExpired.selector);
        arcade.cancelExpired(SID);
    }

    function test_CancelExpired_RevertAfterSettle() public {
        _start();
        bytes memory sig = _sign(signerPk, SID, 12_000, address(token));
        arcade.settle(SID, 12_000, sig);
        vm.warp(block.timestamp + TTL + 1);
        vm.expectRevert(QuizArcade.AlreadySettled.selector);
        arcade.cancelExpired(SID);
    }

    // ── batchCancelExpired ────────────────────────────────────────────────────

    function test_BatchCancelExpired_SkipsBadEntriesNeverReverts() public {
        // Start SID and SID2; settle SID early; then batch-cancel both after TTL.
        _start();
        token.mint(player, STAKE); // top up for second session
        vm.prank(player);
        arcade.startSession(SID2, address(token), STAKE, ROUNDS);

        bytes memory sig = _sign(signerPk, SID, 10_000, address(token));
        arcade.settle(SID, 10_000, sig);

        vm.warp(block.timestamp + TTL + 1);

        bytes32[] memory ids = new bytes32[](2);
        ids[0] = SID;   // already settled — must be skipped, not reverted
        ids[1] = SID2;
        arcade.batchCancelExpired(ids);

        // SID unchanged (settled), SID2 now cancelled.
        assertTrue(arcade.getSession(SID).settled);
        assertTrue(arcade.getSession(SID2).settled);
        assertEq(arcade.lockedForSessions(address(token)), 0);
        _assertSolvent();
    }

    // ── emergencyWithdraw ─────────────────────────────────────────────────────

    function test_EmergencyWithdraw_OnlyWhenPaused() public {
        _start();
        vm.prank(owner);
        vm.expectRevert();
        arcade.emergencyWithdraw(address(token), owner);
    }

    function test_EmergencyWithdraw_SweepsFreeLeavesLocked() public {
        _start();

        vm.startPrank(owner);
        arcade.pause();
        uint256 lockedBefore = arcade.lockedForSessions(address(token));
        arcade.emergencyWithdraw(address(token), owner);
        vm.stopPrank();

        // Locked amount must still be in the contract for player to cancel.
        assertEq(
            token.balanceOf(address(arcade)),
            lockedBefore,
            "locked funds remain after emergency sweep"
        );
        _assertSolvent();

        // Player can still cancel the expired session after a sweep.
        vm.warp(block.timestamp + TTL + 1);
        arcade.cancelExpired(SID);
        assertEq(token.balanceOf(player), EFFECTIVE, "player still refunded");
    }

    // ── treasury / admin ─────────────────────────────────────────────────────

    function test_WithdrawFree_CannotExceedFreeTreasury() public {
        _start();
        uint256 free = arcade.freeTreasury(address(token));
        vm.prank(owner);
        vm.expectRevert();
        arcade.withdrawFree(address(token), free + 1, owner);
    }

    function test_WithdrawFree_CannotTouchReservedFunds() public {
        _start();
        uint256 free = arcade.freeTreasury(address(token));
        vm.prank(owner);
        arcade.withdrawFree(address(token), free, owner);
        assertEq(arcade.freeTreasury(address(token)), 0, "all free withdrawn");
        _assertSolvent();

        // Player can still win from the reserved pool.
        bytes memory sig = _sign(signerPk, SID, 15_000, address(token));
        arcade.settle(SID, 15_000, sig);
        assertEq(token.balanceOf(player), 7.275e18, "reserve pays max win");
    }

    function test_WithdrawFree_OnlyOwner() public {
        vm.prank(player);
        vm.expectRevert();
        arcade.withdrawFree(address(token), 1, player);
    }

    function test_SetSigner_UpdatesAndOnlyOwner() public {
        vm.prank(player);
        vm.expectRevert();
        arcade.setSigner(player);

        address newSigner = makeAddr("newSigner");
        vm.prank(owner);
        arcade.setSigner(newSigner);
        assertEq(arcade.trustedSigner(), newSigner);
    }

    function test_PayoutPool_View() public {
        uint256 beforePool = arcade.payoutPool(address(token));
        assertEq(beforePool, TREASURY, "pool = full treasury before any session");

        _start();
        // pool = (TREASURY + STAKE) - rake - RESERVE = TREASURY + EFFECTIVE - RESERVE
        assertEq(arcade.payoutPool(address(token)), TREASURY + EFFECTIVE - RESERVE, "pool after session");
    }
}
