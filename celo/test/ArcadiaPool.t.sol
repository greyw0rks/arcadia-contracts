// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ArcadiaPool} from "../src/ArcadiaPool.sol";
import {MockERC20} from "./MockERC20.sol";

contract ArcadiaPoolTest is Test {
    bytes32 internal constant RESULTS_TYPEHASH =
        keccak256("Results(uint256 weekId,bytes32 root,uint256 totalPayout)");

    ArcadiaPool internal pool;
    MockERC20   internal token;

    uint256 internal signerPk = 0xA11CE;
    address internal signer;
    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");
    address internal bob   = makeAddr("bob");
    address internal carol = makeAddr("carol");

    uint16 internal constant RAKE_BPS    = 1_500; // 15%, per spec §5.4
    uint64 internal constant CLAIM_WINDOW = 4 weeks;
    uint256 internal constant WEEK = 1;
    uint256 internal constant ENTRY = 1e18; // $1 flat entry

    function setUp() public {
        signer = vm.addr(signerPk);
        pool   = new ArcadiaPool(owner, signer, RAKE_BPS, CLAIM_WINDOW);
        token  = new MockERC20();

        vm.prank(owner);
        pool.enableToken(address(token), true);
        vm.prank(owner);
        pool.openWeek(WEEK, address(token));

        for (uint256 i; i < 3; i++) {
            address p = [alice, bob, carol][i];
            token.mint(p, 100e18);
            vm.prank(p);
            token.approve(address(pool), type(uint256).max);
        }
    }

    // ── helpers ───────────────────────────────────────────────────────────────

    function _net(uint256 gross) internal pure returns (uint256) {
        return gross - (gross * RAKE_BPS / 10_000);
    }

    function _leaf(uint256 weekId, address player, uint256 amount) internal pure returns (bytes32) {
        return keccak256(abi.encode(weekId, player, amount));
    }

    /// Two-leaf merkle tree; OZ's MerkleProof sorts pairs, so hash them sorted.
    function _pair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    function _sign(uint256 weekId, bytes32 root, uint256 totalPayout) internal view returns (bytes memory) {
        bytes32 structHash = keccak256(abi.encode(RESULTS_TYPEHASH, weekId, root, totalPayout));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", _domainSeparator(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _domainSeparator() internal view returns (bytes32) {
        (, string memory name, string memory version, uint256 chainId, address verifying,,) =
            pool.eip712Domain();
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256(bytes(version)),
                chainId,
                verifying
            )
        );
    }

    /// Alice + Bob enter, week closes, results published paying them `aliceAmt` / `bobAmt`.
    function _publishTwoPlayerWeek(uint256 aliceAmt, uint256 bobAmt)
        internal
        returns (bytes32 la, bytes32 lb, bytes32 root)
    {
        vm.prank(alice); pool.enter(WEEK, ENTRY);
        vm.prank(bob);   pool.enter(WEEK, ENTRY);
        vm.prank(owner); pool.closeWeek(WEEK);

        la = _leaf(WEEK, alice, aliceAmt);
        lb = _leaf(WEEK, bob, bobAmt);
        root = _pair(la, lb);
        pool.publishResults(WEEK, root, aliceAmt + bobAmt, _sign(WEEK, root, aliceAmt + bobAmt));
    }

    // ── the property the whole design rests on ────────────────────────────────

    function test_potIsTheCeiling_publishCannotOverAllocate() public {
        vm.prank(alice); pool.enter(WEEK, ENTRY);
        vm.prank(owner); pool.closeWeek(WEEK);

        uint256 pot = pool.getWeek(WEEK).pot;
        bytes32 root = _leaf(WEEK, alice, pot + 1);
        // Build the signature BEFORE expectRevert — _sign reads eip712Domain(), and expectRevert
        // would otherwise bind to that staticcall instead of publishResults.
        bytes memory sig = _sign(WEEK, root, pot + 1);

        vm.expectRevert(abi.encodeWithSelector(ArcadiaPool.PayoutExceedsPot.selector, pot + 1, pot));
        pool.publishResults(WEEK, root, pot + 1, sig);
    }

    /// Even if a compromised signer publishes an over-allocated root, claims cannot drain past the
    /// pot. publishResults' check is the first line; this is the one that actually holds funds.
    function test_potIsTheCeiling_claimsCannotExceedPotEvenWithBadRoot() public {
        vm.prank(alice); pool.enter(WEEK, ENTRY);
        vm.prank(bob);   pool.enter(WEEK, ENTRY);
        vm.prank(owner); pool.closeWeek(WEEK);

        uint256 pot = pool.getWeek(WEEK).pot;

        // A root that pays each of them the ENTIRE pot — totalPayout understated to slip past publish.
        bytes32 la = _leaf(WEEK, alice, pot);
        bytes32 lb = _leaf(WEEK, bob, pot);
        bytes32 root = _pair(la, lb);
        pool.publishResults(WEEK, root, pot, _sign(WEEK, root, pot));

        bytes32[] memory pa = new bytes32[](1); pa[0] = lb;
        bytes32[] memory pb = new bytes32[](1); pb[0] = la;

        vm.prank(alice);
        pool.claim(WEEK, pot, pa);          // drains the pot legitimately

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ArcadiaPool.PayoutExceedsPot.selector, pot, 0));
        pool.claim(WEEK, pot, pb);          // second claim has nothing left

        assertEq(token.balanceOf(address(pool)), pool.freeTreasury(address(token)));
    }

    function testFuzz_claimsNeverExceedPot(uint96 a, uint96 b) public {
        vm.prank(alice); pool.enter(WEEK, ENTRY);
        vm.prank(bob);   pool.enter(WEEK, ENTRY);
        vm.prank(owner); pool.closeWeek(WEEK);

        uint256 pot = pool.getWeek(WEEK).pot;
        vm.assume(uint256(a) + uint256(b) <= pot);

        bytes32 la = _leaf(WEEK, alice, a);
        bytes32 lb = _leaf(WEEK, bob, b);
        bytes32 root = _pair(la, lb);
        pool.publishResults(WEEK, root, uint256(a) + uint256(b), _sign(WEEK, root, uint256(a) + uint256(b)));

        bytes32[] memory pa = new bytes32[](1); pa[0] = lb;
        bytes32[] memory pb = new bytes32[](1); pb[0] = la;
        vm.prank(alice); pool.claim(WEEK, a, pa);
        vm.prank(bob);   pool.claim(WEEK, b, pb);

        assertLe(pool.getWeek(WEEK).claimed, pot);
    }

    // ── entries and rake ──────────────────────────────────────────────────────

    function test_rakeIsTakenAtEntryAndNeverEntersThePot() public {
        vm.prank(alice); pool.enter(WEEK, ENTRY);
        assertEq(pool.getWeek(WEEK).pot, _net(ENTRY));
        assertEq(pool.freeTreasury(address(token)), ENTRY - _net(ENTRY));
    }

    function test_ticketsAndRebuysFeedTheSamePot() public {
        vm.prank(alice); pool.enter(WEEK, ENTRY);
        vm.prank(alice); pool.rebuy(WEEK, ENTRY);
        vm.prank(alice); pool.buyRounds(WEEK, 1e17);
        assertEq(pool.getWeek(WEEK).pot, _net(ENTRY) * 2 + _net(1e17));
    }

    function test_entrantsCountedOnce() public {
        vm.prank(alice); pool.enter(WEEK, ENTRY);
        vm.prank(alice); pool.rebuy(WEEK, ENTRY);
        vm.prank(bob);   pool.enter(WEEK, ENTRY);
        assertEq(pool.getWeek(WEEK).entrants, 2);
    }

    function test_cannotEnterUnopenedOrClosedWeek() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ArcadiaPool.WeekNotOpen.selector, uint256(99)));
        pool.enter(99, ENTRY);

        vm.prank(owner); pool.closeWeek(WEEK);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ArcadiaPool.WeekNotOpen.selector, WEEK));
        pool.enter(WEEK, ENTRY);
    }

    // ── claims ────────────────────────────────────────────────────────────────

    function test_claimPaysAndIsOnceOnly() public {
        (bytes32 la, bytes32 lb,) = _publishTwoPlayerWeek(1e18, 5e17);
        bytes32[] memory proof = new bytes32[](1); proof[0] = lb;

        uint256 before = token.balanceOf(alice);
        vm.prank(alice); pool.claim(WEEK, 1e18, proof);
        assertEq(token.balanceOf(alice) - before, 1e18);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ArcadiaPool.AlreadyClaimed.selector, WEEK, alice));
        pool.claim(WEEK, 1e18, proof);
        la; // silence unused
    }

    function test_cannotClaimSomeoneElsesAmount() public {
        (bytes32 la, bytes32 lb,) = _publishTwoPlayerWeek(1e18, 5e17);
        bytes32[] memory proof = new bytes32[](1); proof[0] = lb;

        // Carol has no leaf; alice's proof does not authorise her.
        vm.prank(carol);
        vm.expectRevert(ArcadiaPool.BadProof.selector);
        pool.claim(WEEK, 1e18, proof);
        la;
    }

    function test_cannotInflateOwnAmount() public {
        (, bytes32 lb,) = _publishTwoPlayerWeek(1e18, 5e17);
        bytes32[] memory proof = new bytes32[](1); proof[0] = lb;

        vm.prank(alice);
        vm.expectRevert(ArcadiaPool.BadProof.selector);
        pool.claim(WEEK, 2e18, proof);
    }

    /// weekId is inside the leaf specifically so a proof cannot be replayed into another week.
    function test_proofFromOneWeekIsWorthlessInAnother() public {
        (bytes32 la, bytes32 lb,) = _publishTwoPlayerWeek(1e18, 5e17);

        uint256 week2 = 2;
        vm.prank(owner); pool.openWeek(week2, address(token));
        vm.prank(carol); pool.enter(week2, ENTRY);
        vm.prank(owner); pool.closeWeek(week2);
        bytes32 root2 = _leaf(week2, carol, 1e17);
        pool.publishResults(week2, root2, 1e17, _sign(week2, root2, 1e17));

        bytes32[] memory proof = new bytes32[](1); proof[0] = lb;
        vm.prank(alice);
        vm.expectRevert(ArcadiaPool.BadProof.selector);
        pool.claim(week2, 1e18, proof);
        la;
    }

    function test_claimRejectedAfterWindow() public {
        (bytes32 la, bytes32 lb,) = _publishTwoPlayerWeek(1e18, 5e17);
        bytes32[] memory proof = new bytes32[](1); proof[0] = lb;

        vm.warp(block.timestamp + CLAIM_WINDOW + 1);
        vm.prank(alice);
        vm.expectRevert();
        pool.claim(WEEK, 1e18, proof);
        la;
    }

    // ── signature ─────────────────────────────────────────────────────────────

    function test_unsignedOrWrongSignerRootRejected() public {
        vm.prank(alice); pool.enter(WEEK, ENTRY);
        vm.prank(owner); pool.closeWeek(WEEK);

        bytes32 root = _leaf(WEEK, alice, 1e17);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0xBEEF, keccak256("nonsense"));
        vm.expectRevert(ArcadiaPool.BadSignature.selector);
        pool.publishResults(WEEK, root, 1e17, abi.encodePacked(r, s, v));
    }

    function test_cannotPublishTwice() public {
        (,, bytes32 root) = _publishTwoPlayerWeek(1e18, 5e17);
        bytes memory sig = _sign(WEEK, root, 1.5e18);
        vm.expectRevert(abi.encodeWithSelector(ArcadiaPool.AlreadyPublished.selector, WEEK));
        pool.publishResults(WEEK, root, 1.5e18, sig);
    }

    function test_cannotPublishBeforeClose() public {
        vm.prank(alice); pool.enter(WEEK, ENTRY);
        bytes32 root = _leaf(WEEK, alice, 1e17);
        bytes memory sig = _sign(WEEK, root, 1e17);
        vm.expectRevert(abi.encodeWithSelector(ArcadiaPool.WeekNotClosed.selector, WEEK));
        pool.publishResults(WEEK, root, 1e17, sig);
    }

    // ── sweep ─────────────────────────────────────────────────────────────────

    function test_unclaimedRollsForwardNotToThePlatform() public {
        (bytes32 la, bytes32 lb,) = _publishTwoPlayerWeek(1e18, 5e17);
        bytes32[] memory proof = new bytes32[](1); proof[0] = lb;
        vm.prank(alice); pool.claim(WEEK, 1e18, proof);   // bob never claims

        uint256 week2 = 2;
        vm.prank(owner); pool.openWeek(week2, address(token));
        uint256 remainder = pool.unclaimed(WEEK);
        assertGt(remainder, 0);

        vm.warp(block.timestamp + CLAIM_WINDOW + 1);
        pool.sweepWeek(WEEK, week2);   // permissionless — no prank

        assertEq(pool.getWeek(week2).pot, remainder);
        assertEq(pool.unclaimed(WEEK), 0);
        la;
    }

    function test_cannotSweepBeforeWindowCloses() public {
        _publishTwoPlayerWeek(1e18, 5e17);
        uint256 week2 = 2;
        vm.prank(owner); pool.openWeek(week2, address(token));
        vm.expectRevert();
        pool.sweepWeek(WEEK, week2);
    }

    /// Sweeping into a dead or differently-denominated week would strand the funds again.
    function test_cannotSweepIntoAnInvalidTarget() public {
        _publishTwoPlayerWeek(1e18, 5e17);
        vm.warp(block.timestamp + CLAIM_WINDOW + 1);
        vm.expectRevert(ArcadiaPool.NoRollForwardTarget.selector);
        pool.sweepWeek(WEEK, 999); // never opened

        MockERC20 other = new MockERC20();
        vm.prank(owner); pool.enableToken(address(other), true);
        vm.prank(owner); pool.openWeek(3, address(other));
        vm.expectRevert(ArcadiaPool.NoRollForwardTarget.selector);
        pool.sweepWeek(WEEK, 3); // wrong token
    }

    // ── refund path — the backend-failure case ────────────────────────────────

    function test_refundWhenResultsNeverPublished() public {
        vm.prank(alice); pool.enter(WEEK, ENTRY);
        vm.prank(bob);   pool.enter(WEEK, ENTRY);
        vm.prank(owner); pool.closeWeek(WEEK);

        vm.warp(block.timestamp + CLAIM_WINDOW + 1);

        uint256 before = token.balanceOf(alice);
        vm.prank(alice); pool.refund(WEEK);
        assertEq(token.balanceOf(alice) - before, _net(ENTRY));

        // Not twice.
        vm.prank(alice);
        vm.expectRevert(ArcadiaPool.NothingToRefund.selector);
        pool.refund(WEEK);
    }

    function test_noRefundOnceResultsExist() public {
        _publishTwoPlayerWeek(1e18, 5e17);
        vm.warp(block.timestamp + CLAIM_WINDOW + 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ArcadiaPool.ResultsPublished.selector, WEEK));
        pool.refund(WEEK);
    }

    function test_noRefundBeforeTheWindowElapses() public {
        vm.prank(alice); pool.enter(WEEK, ENTRY);
        vm.prank(owner); pool.closeWeek(WEEK);
        vm.prank(alice);
        vm.expectRevert();
        pool.refund(WEEK);
    }

    /// M-1 (see docs/V2_POOL_AUDIT.md): once the refund window is open, publishResults must be
    /// terminal — otherwise a player who already refunded could also claim against a late-published
    /// root. The publish is rejected at exactly closedAt + claimWindow + 1.
    function test_cannotPublishOnceRefundWindowIsOpen() public {
        vm.prank(alice); pool.enter(WEEK, ENTRY);
        vm.prank(bob);   pool.enter(WEEK, ENTRY);
        vm.prank(owner); pool.closeWeek(WEEK);

        uint64 refundOpensAt = pool.getWeek(WEEK).closedAt + CLAIM_WINDOW;
        vm.warp(uint256(refundOpensAt) + 1);

        // Alice refunds first — this is what a late publish would let her double-collect on.
        vm.prank(alice); pool.refund(WEEK);

        bytes32 root = _leaf(WEEK, alice, ENTRY);
        bytes memory sig = _sign(WEEK, root, ENTRY);
        vm.expectRevert(abi.encodeWithSelector(ArcadiaPool.ClaimWindowClosed.selector, refundOpensAt));
        pool.publishResults(WEEK, root, ENTRY, sig);
    }

    /// The boundary: publishing is still allowed at exactly the deadline, only rejected after it.
    function test_canStillPublishAtTheRefundDeadline() public {
        vm.prank(alice); pool.enter(WEEK, ENTRY);
        vm.prank(owner); pool.closeWeek(WEEK);

        uint64 refundOpensAt = pool.getWeek(WEEK).closedAt + CLAIM_WINDOW;
        vm.warp(refundOpensAt); // exactly at the deadline — not past it

        uint256 pay = _net(ENTRY); // the pot is net of rake
        bytes32 root = _leaf(WEEK, alice, pay);
        pool.publishResults(WEEK, root, pay, _sign(WEEK, root, pay));
        assertEq(uint8(pool.getWeek(WEEK).status), uint8(ArcadiaPool.WeekStatus.Published));
    }

    // ── pause must not strand funds ───────────────────────────────────────────

    function test_pauseBlocksEntriesButNotClaims() public {
        (bytes32 la, bytes32 lb,) = _publishTwoPlayerWeek(1e18, 5e17);

        vm.prank(owner); pool.pause();

        uint256 week2 = 2;
        vm.prank(owner); pool.openWeek(week2, address(token));
        vm.prank(carol);
        vm.expectRevert();
        pool.enter(week2, ENTRY);

        // Claims still work — a pause must never trap money already in a pot.
        bytes32[] memory proof = new bytes32[](1); proof[0] = lb;
        vm.prank(alice); pool.claim(WEEK, 1e18, proof);
        assertEq(token.balanceOf(alice), 100e18 - ENTRY + 1e18);
        la;
    }

    // ── treasury ──────────────────────────────────────────────────────────────

    function test_ownerWithdrawsRakeOnlyNeverThePot() public {
        vm.prank(alice); pool.enter(WEEK, ENTRY);
        uint256 rake = ENTRY - _net(ENTRY);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(ArcadiaPool.AmountExceedsFree.selector, rake + 1, rake));
        pool.withdrawFree(address(token), rake + 1, owner);

        vm.prank(owner);
        pool.withdrawFree(address(token), rake, owner);
        assertEq(token.balanceOf(owner), rake);
        // The pot is untouched and still fully backed.
        assertEq(token.balanceOf(address(pool)), pool.getWeek(WEEK).pot);
    }

    function test_celoErc20IsRejected() public {
        vm.prank(owner);
        vm.expectRevert(ArcadiaPool.CELONotAllowed.selector);
        pool.enableToken(0x471EcE3750Da237f93B8E339c536989b8978a438, true);
    }

    function test_leafForMatchesTheContractsOwnHashing() public view {
        assertEq(pool.leafFor(WEEK, alice, 1e18), _leaf(WEEK, alice, 1e18));
    }

    // ── daily check-in ────────────────────────────────────────────────────────

    function test_checkInIsOncePerUtcDay() public {
        vm.warp(1 days * 20_000 + 3 hours);
        uint256 today = block.timestamp / 1 days;

        vm.prank(alice);
        pool.checkIn(WEEK);
        assertTrue(pool.checkedInToday(alice));
        (uint256 day, bool ever) = pool.lastCheckInDay(alice);
        assertEq(day, today);
        assertTrue(ever);

        // Later the same UTC day — one activity record per player per day, not unbounded repeats.
        vm.warp(block.timestamp + 10 hours);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ArcadiaPool.AlreadyCheckedIn.selector, alice, today));
        pool.checkIn(WEEK);

        // Next UTC day it opens again.
        vm.warp((today + 1) * 1 days + 1);
        assertFalse(pool.checkedInToday(alice));
        vm.prank(alice);
        pool.checkIn(WEEK);
        (day,) = pool.lastCheckInDay(alice);
        assertEq(day, today + 1);
    }

    /// Regression: an unset mapping slot is 0 and day 0 is a real day, so a naive
    /// `lastCheckIn[p] == today` reads every player as already checked in at the unix epoch —
    /// which is also Foundry's default block timestamp. The cursor is stored offset by one.
    function test_checkInWorksOnDayZero() public {
        vm.warp(0);
        assertFalse(pool.checkedInToday(alice));
        (, bool ever) = pool.lastCheckInDay(alice);
        assertFalse(ever);

        vm.prank(alice);
        pool.checkIn(WEEK);
        assertTrue(pool.checkedInToday(alice));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ArcadiaPool.AlreadyCheckedIn.selector, alice, 0));
        pool.checkIn(WEEK);
    }

    function test_checkInIsPerPlayer() public {
        vm.prank(alice);
        pool.checkIn(WEEK);
        assertTrue(pool.checkedInToday(alice));
        // Alice checking in must not open Bob's day.
        assertFalse(pool.checkedInToday(bob));

        vm.prank(bob);
        pool.checkIn(WEEK);
        assertTrue(pool.checkedInToday(bob));
    }

    /// The property that keeps this safe to add to a money contract: it moves nothing.
    function test_checkInTouchesNoMoney() public {
        vm.prank(alice);
        pool.enter(WEEK, ENTRY);

        uint256 potBefore    = pool.getWeek(WEEK).pot;
        uint256 rakeBefore   = pool.freeTreasury(address(token));
        uint256 balBefore    = token.balanceOf(address(pool));
        uint256 aliceBefore  = token.balanceOf(alice);
        uint256 contribBefore = pool.contributed(WEEK, alice);

        vm.prank(alice);
        pool.checkIn(WEEK);

        assertEq(pool.getWeek(WEEK).pot, potBefore);
        assertEq(pool.freeTreasury(address(token)), rakeBefore);
        assertEq(token.balanceOf(address(pool)), balBefore);
        assertEq(token.balanceOf(alice), aliceBefore);
        assertEq(pool.contributed(WEEK, alice), contribBefore);
        assertEq(pool.getWeek(WEEK).entrants, 1);
    }

    /// A check-in is not a contribution, so it must not depend on week state — otherwise the first
    /// check-in of a week fails until the operator opens it.
    function test_checkInWorksForAnUnopenedWeek() public {
        vm.prank(alice);
        pool.checkIn(999_999);
        assertTrue(pool.checkedInToday(alice));
        // Emitting a weekId did not bring that week into existence.
        assertEq(uint8(pool.getWeek(999_999).status), uint8(0));
    }

    function test_checkInHaltsWhenPaused() public {
        vm.prank(owner);
        pool.pause();
        vm.prank(alice);
        vm.expectRevert();
        pool.checkIn(WEEK);
    }
}
