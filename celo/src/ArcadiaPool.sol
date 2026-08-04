// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

// ─────────────────────────────────────────────────────────────────────────────
// ArcadiaPool — weekly pooled buy-in economy (Arcadia V2)
//
// NOT an extension of QuizArcade.sol. That contract is a house-treasury model: the house reserves
// stake × maxMultiplier per session and pays winners from its own funds, so skilled play can drain
// it and every session needs a solvency check. This inverts the flow — players fund a weekly pot and
// the contract redistributes it.
//
// The consequence is the property this contract is built around:
//
//     THE POT IS THE CEILING. Payouts for a week can never exceed what that week took in.
//
// There is no reserve, no house exposure and no solvency check, because insolvency is structurally
// impossible. A wrong or malicious results root can at worst misallocate one week's pot; it cannot
// reach another week's funds or the rake treasury.
//
// Settlement is a backend-signed merkle root, not a push loop. At 10k players a push settlement is
// ~250M gas against Celo's ~50M block limit, and the cost lands entirely on the platform. A root is
// O(1) on-chain regardless of participant count and each player pays their own claim gas. Pull also
// isolates failure: one player at a reverting address cannot block everyone else's payout.
//
// The contract knows nothing about multipliers, difficulty or the pass mark. It receives final
// amounts. Those parameters are expected to change weekly (see server/v2/scoring.ts) and must not
// be frozen into a money contract.
//
// See docs/ARCADIA_POOL_SCOPE.md in the backend repo for the full rationale.
// ─────────────────────────────────────────────────────────────────────────────

import {Ownable}          from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable}         from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard}  from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {EIP712}           from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA}            from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MerkleProof}      from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {IERC20}           from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20}        from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

contract ArcadiaPool is Ownable, Pausable, ReentrancyGuard, EIP712 {
    using SafeERC20 for IERC20;

    // ── Constants ─────────────────────────────────────────────────────────────

    uint256 public constant BPS          = 10_000;
    uint16  public constant MAX_RAKE_BPS = 2_000; // hard cap: 20%

    // CELO is simultaneously a native token and an ERC-20, so balanceOf(this) would include native
    // CELO from gas refunds or stray sends. Same guard as QuizArcade.
    address private constant CELO_ERC20 = 0x471EcE3750Da237f93B8E339c536989b8978a438;

    bytes32 private constant RESULTS_TYPEHASH =
        keccak256("Results(uint256 weekId,bytes32 root,uint256 totalPayout)");

    // ── Config ────────────────────────────────────────────────────────────────

    address public trustedSigner;
    uint16  public rakeBps;

    /// How long after results are published a player may still claim. After this anyone may sweep
    /// the remainder into the next week. Also the deadline for the no-results refund path.
    uint64  public claimWindow;

    mapping(address => bool)    public tokenEnabled;
    /// Accumulated rake. Never part of any pot — withdrawable by the owner.
    mapping(address => uint256) public freeTreasury;

    // ── Week state ────────────────────────────────────────────────────────────

    enum WeekStatus { None, Open, Closed, Published, Swept }

    struct Week {
        WeekStatus status;
        address    token;
        uint256    pot;          // claimable total: entries + rebuys + tickets, net of rake
        uint256    claimed;      // paid out so far; the invariant is claimed <= pot
        bytes32    root;
        uint64     publishedAt;  // 0 until published
        uint64     closedAt;     // 0 until closed — starts the refund clock if never published
        uint256    entrants;
    }

    mapping(uint256 => Week) private _weeks;

    /// weekId => player => has claimed. Claims are all-or-nothing, once per week.
    mapping(uint256 => mapping(address => bool)) public hasClaimed;

    /// weekId => player => total contributed. Basis for the refund path if results never land.
    mapping(uint256 => mapping(address => uint256)) public contributed;

    /// player => UTC day index (unix days) of their last check-in, PLUS ONE. Zero means "never".
    /// The offset exists because day 0 is a real value and an unset mapping slot is also 0, so
    /// without it a player who has never checked in reads as already checked in. Use
    /// lastCheckInDay() rather than reading this directly.
    mapping(address => uint256) public checkInCursor;

    // ── Errors ────────────────────────────────────────────────────────────────

    error ZeroAddress();
    error ZeroAmount();
    error TokenNotEnabled(address token);
    error CELONotAllowed();
    error RakeTooHigh(uint16 provided, uint16 max);
    error WeekExists(uint256 weekId);
    error WeekNotOpen(uint256 weekId);
    error WeekNotClosed(uint256 weekId);
    error WeekNotPublished(uint256 weekId);
    error AlreadyPublished(uint256 weekId);
    error AlreadyClaimed(uint256 weekId, address player);
    error BadSignature();
    error BadProof();
    error PayoutExceedsPot(uint256 requested, uint256 available);
    error ClaimWindowOpen(uint64 until);
    error ClaimWindowClosed(uint64 until);
    error NothingToRefund();
    error ResultsPublished(uint256 weekId);
    error AmountExceedsFree(uint256 requested, uint256 available);
    error NoRollForwardTarget();
    error AlreadyCheckedIn(address player, uint256 day);

    // ── Events ────────────────────────────────────────────────────────────────

    event WeekOpened(uint256 indexed weekId, address indexed token);
    event Entered(uint256 indexed weekId, address indexed player, uint256 gross, uint256 net, uint8 kind);
    event WeekClosed(uint256 indexed weekId, uint256 pot, uint256 entrants);
    event ResultsPublished_(uint256 indexed weekId, bytes32 root, uint256 totalPayout);
    event Claimed(uint256 indexed weekId, address indexed player, uint256 amount);
    event WeekSwept(uint256 indexed weekId, uint256 indexed intoWeekId, uint256 amount);
    event Refunded(uint256 indexed weekId, address indexed player, uint256 amount);
    event FreeWithdrawn(address indexed token, uint256 amount, address to);
    event SignerUpdated(address oldSigner, address newSigner);
    event TokenEnabled(address token, bool enabled);

    /// @notice A player opened their play day. Free-value, no token movement — see checkIn().
    event CheckedIn(address indexed player, uint256 indexed day, uint256 weekId);

    // Entry kinds, for off-chain accounting.
    uint8 private constant KIND_ENTRY  = 0;
    uint8 private constant KIND_REBUY  = 1;
    uint8 private constant KIND_TICKET = 2;

    // ── Constructor ───────────────────────────────────────────────────────────

    constructor(
        address owner_,
        address signer_,
        uint16  rakeBps_,
        uint64  claimWindow_
    ) Ownable(owner_) EIP712("ArcadiaPool", "1") {
        if (signer_ == address(0)) revert ZeroAddress();
        if (rakeBps_ > MAX_RAKE_BPS) revert RakeTooHigh(rakeBps_, MAX_RAKE_BPS);
        trustedSigner = signer_;
        rakeBps       = rakeBps_;
        claimWindow   = claimWindow_;
    }

    // ── Week lifecycle ────────────────────────────────────────────────────────

    function openWeek(uint256 weekId, address token) external onlyOwner {
        if (!tokenEnabled[token]) revert TokenNotEnabled(token);
        if (_weeks[weekId].status != WeekStatus.None) revert WeekExists(weekId);
        _weeks[weekId].status = WeekStatus.Open;
        _weeks[weekId].token  = token;
        emit WeekOpened(weekId, token);
    }

    /// @notice Weekly buy-in. Rake is taken here; the remainder joins the pot.
    function enter(uint256 weekId, uint256 amount) external nonReentrant whenNotPaused {
        _contribute(weekId, amount, KIND_ENTRY);
    }

    /// @notice Re-entry after a bust. Same price and same split — the contract does not distinguish
    ///         them economically; the kind is emitted for off-chain accounting only.
    function rebuy(uint256 weekId, uint256 amount) external nonReentrant whenNotPaused {
        _contribute(weekId, amount, KIND_REBUY);
    }

    /// @notice Extra-round tickets. Per spec §5.1 these are NOT a separate non-pooled fee — they
    ///         flow into the same pot/rake split as entries.
    function buyRounds(uint256 weekId, uint256 amount) external nonReentrant whenNotPaused {
        _contribute(weekId, amount, KIND_TICKET);
    }

    // ── Daily check-in ────────────────────────────────────────────────────────

    /// @notice Open today's play. Unlocks the day's free-round allowance off-chain.
    ///
    /// @dev Deliberately touches NO money. It moves no tokens, reads no week state and cannot
    ///      revert on pot or rake conditions — so the worst a bug here can do is deny someone their
    ///      free rounds. It is placed outside the money paths for exactly that reason, and is
    ///      `whenNotPaused` only so a paused contract stops issuing activity it cannot honour.
    ///
    ///      The day index is `block.timestamp / 1 days` — unix days, UTC, matching dayKeyFor() in
    ///      server/v2/week.ts. Both sides must agree or a player checks in and the backend still
    ///      considers the day unopened.
    ///
    ///      Idempotent per day by construction: a second call in the same UTC day reverts with
    ///      AlreadyCheckedIn rather than emitting again. That matters for what this is FOR — one
    ///      event per player per active day is a truthful activity record; unbounded repeats would
    ///      be self-generated volume, which is both dishonest and trivially discounted.
    ///
    ///      `weekId` is emitted for off-chain joins only. It is NOT validated: a check-in is not a
    ///      contribution, and requiring an open week would make the first check-in of a week fail
    ///      before the operator opens it.
    function checkIn(uint256 weekId) external whenNotPaused {
        uint256 today = block.timestamp / 1 days;
        if (checkInCursor[msg.sender] == today + 1) revert AlreadyCheckedIn(msg.sender, today);
        checkInCursor[msg.sender] = today + 1;
        emit CheckedIn(msg.sender, today, weekId);
    }

    /// @notice Whether `player` has already opened the current UTC day.
    function checkedInToday(address player) external view returns (bool) {
        return checkInCursor[player] == block.timestamp / 1 days + 1;
    }

    /// @notice Day index of `player`'s last check-in, and whether they have ever checked in.
    function lastCheckInDay(address player) external view returns (uint256 day, bool everCheckedIn) {
        uint256 cursor = checkInCursor[player];
        return (cursor == 0 ? 0 : cursor - 1, cursor != 0);
    }

    function closeWeek(uint256 weekId) external onlyOwner {
        Week storage w = _weeks[weekId];
        if (w.status != WeekStatus.Open) revert WeekNotOpen(weekId);
        w.status   = WeekStatus.Closed;
        w.closedAt = uint64(block.timestamp);
        emit WeekClosed(weekId, w.pot, w.entrants);
    }

    /**
     * @notice Publish the week's results as a merkle root.
     * @param  totalPayout Sum of all leaf amounts. Checked against the pot here so an over-allocated
     *         root is rejected at publish time rather than discovered when the last claimant fails.
     *
     * Callable by anyone holding a valid signature — the EIP-712 signature is the authorisation,
     * matching QuizArcade's settle().
     */
    function publishResults(
        uint256 weekId,
        bytes32 root,
        uint256 totalPayout,
        bytes calldata signature
    ) external nonReentrant {
        Week storage w = _weeks[weekId];
        if (w.status == WeekStatus.Published || w.status == WeekStatus.Swept)
            revert AlreadyPublished(weekId);
        if (w.status != WeekStatus.Closed) revert WeekNotClosed(weekId);

        // Once the refund window is open, players may already have pulled their contributions back
        // via refund() — which does not set hasClaimed. Publishing after that point would let a
        // refunded player also claim against the root (double-dip, bounded by the pot but corrupting
        // the tally). Make "never published in time" terminal: after this deadline only refunds drain
        // the week. See docs/V2_POOL_AUDIT.md, finding M-1.
        uint64 refundOpensAt = w.closedAt + claimWindow;
        if (block.timestamp > refundOpensAt) revert ClaimWindowClosed(refundOpensAt);

        if (totalPayout > w.pot) revert PayoutExceedsPot(totalPayout, w.pot);

        bytes32 structHash = keccak256(abi.encode(RESULTS_TYPEHASH, weekId, root, totalPayout));
        if (ECDSA.recover(_hashTypedDataV4(structHash), signature) != trustedSigner)
            revert BadSignature();

        w.status      = WeekStatus.Published;
        w.root        = root;
        w.publishedAt = uint64(block.timestamp);
        emit ResultsPublished_(weekId, root, totalPayout);
    }

    // ── Claims ────────────────────────────────────────────────────────────────

    /**
     * @notice Claim a payout against the published root.
     *
     * The leaf binds weekId, so a proof valid for one week can never be replayed against another
     * week's root. `amount` is absolute rather than a share, so the contract performs no division
     * and cannot drift from the off-chain tally.
     */
    function claim(
        uint256 weekId,
        uint256 amount,
        bytes32[] calldata proof
    ) external nonReentrant {
        Week storage w = _weeks[weekId];
        if (w.status != WeekStatus.Published) revert WeekNotPublished(weekId);
        if (hasClaimed[weekId][msg.sender]) revert AlreadyClaimed(weekId, msg.sender);

        uint64 deadline = w.publishedAt + claimWindow;
        if (block.timestamp > deadline) revert ClaimWindowClosed(deadline);

        bytes32 leaf = keccak256(abi.encode(weekId, msg.sender, amount));
        if (!MerkleProof.verify(proof, w.root, leaf)) revert BadProof();

        // Defence in depth: publishResults already checks totalPayout <= pot, but this holds the
        // invariant even against a signer that publishes an over-allocated root.
        uint256 remaining = w.pot - w.claimed;
        if (amount > remaining) revert PayoutExceedsPot(amount, remaining);

        hasClaimed[weekId][msg.sender] = true;
        w.claimed += amount;

        IERC20(w.token).safeTransfer(msg.sender, amount);
        emit Claimed(weekId, msg.sender, amount);
    }

    /**
     * @notice After the claim window closes, fold what is left into another week's pot.
     *
     * Permissionless by design: unclaimed player money must not depend on the operator to move.
     * It rolls forward rather than returning to the platform — otherwise the platform would have an
     * incentive to make claiming difficult. The rake was already taken at entry.
     */
    function sweepWeek(uint256 weekId, uint256 intoWeekId) external nonReentrant {
        Week storage w = _weeks[weekId];
        if (w.status != WeekStatus.Published) revert WeekNotPublished(weekId);

        uint64 deadline = w.publishedAt + claimWindow;
        if (block.timestamp <= deadline) revert ClaimWindowOpen(deadline);

        Week storage target = _weeks[intoWeekId];
        // Must be a live week using the same token, or the funds would be stranded again — or worse,
        // credited to a pot denominated in a different asset.
        if (target.status != WeekStatus.Open || target.token != w.token) revert NoRollForwardTarget();

        uint256 remainder = w.pot - w.claimed;
        w.status = WeekStatus.Swept;
        if (remainder > 0) {
            w.claimed  = w.pot;   // the week is fully accounted for
            target.pot += remainder;
        }
        emit WeekSwept(weekId, intoWeekId, remainder);
    }

    /**
     * @notice Recover a contribution when a week closed but results were never published.
     *
     * The pool analogue of QuizArcade's cancelExpired(). Without this, a backend failure at
     * settlement time would strand every entrant's money permanently — the pot has no owner and
     * no other path out.
     */
    function refund(uint256 weekId) external nonReentrant {
        Week storage w = _weeks[weekId];
        if (w.status == WeekStatus.Published || w.status == WeekStatus.Swept)
            revert ResultsPublished(weekId);
        if (w.status != WeekStatus.Closed) revert WeekNotClosed(weekId);

        uint64 deadline = w.closedAt + claimWindow;
        if (block.timestamp <= deadline) revert ClaimWindowOpen(deadline);

        uint256 amount = contributed[weekId][msg.sender];
        if (amount == 0) revert NothingToRefund();

        // Refunds return the NET contribution — rake was taken at entry and is not part of the pot.
        contributed[weekId][msg.sender] = 0;
        w.claimed += amount;

        IERC20(w.token).safeTransfer(msg.sender, amount);
        emit Refunded(weekId, msg.sender, amount);
    }

    // ── Owner ─────────────────────────────────────────────────────────────────

    function withdrawFree(address token, uint256 amount, address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (amount > freeTreasury[token]) revert AmountExceedsFree(amount, freeTreasury[token]);
        freeTreasury[token] -= amount;
        IERC20(token).safeTransfer(to, amount);
        emit FreeWithdrawn(token, amount, to);
    }

    function enableToken(address token, bool enabled) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        if (token == CELO_ERC20) revert CELONotAllowed();
        tokenEnabled[token] = enabled;
        emit TokenEnabled(token, enabled);
    }

    function setSigner(address signer_) external onlyOwner {
        if (signer_ == address(0)) revert ZeroAddress();
        emit SignerUpdated(trustedSigner, signer_);
        trustedSigner = signer_;
    }

    function setRakeBps(uint16 rakeBps_) external onlyOwner {
        if (rakeBps_ > MAX_RAKE_BPS) revert RakeTooHigh(rakeBps_, MAX_RAKE_BPS);
        rakeBps = rakeBps_;
    }

    function setClaimWindow(uint64 window) external onlyOwner { claimWindow = window; }

    /// @notice Pausing blocks new entries only. Claims, refunds and sweeps keep working, so a pause
    ///         can never strand player funds that are already in a pot.
    function pause()   external onlyOwner { _pause(); }
    function unpause() external onlyOwner { _unpause(); }

    // ── Views ─────────────────────────────────────────────────────────────────

    function getWeek(uint256 weekId) external view returns (Week memory) {
        return _weeks[weekId];
    }

    /// @notice What is still claimable for a week.
    function unclaimed(uint256 weekId) external view returns (uint256) {
        Week storage w = _weeks[weekId];
        return w.pot - w.claimed;
    }

    /// @notice The leaf a player's proof must hash to. Exposed so the backend and any independent
    ///         verifier build leaves identically.
    function leafFor(uint256 weekId, address player, uint256 amount) external pure returns (bytes32) {
        return keccak256(abi.encode(weekId, player, amount));
    }

    // ── Internal ──────────────────────────────────────────────────────────────

    function _contribute(uint256 weekId, uint256 amount, uint8 kind) internal {
        Week storage w = _weeks[weekId];
        if (w.status != WeekStatus.Open) revert WeekNotOpen(weekId);
        if (amount == 0) revert ZeroAmount();

        IERC20(w.token).safeTransferFrom(msg.sender, address(this), amount);

        uint256 rake = amount * rakeBps / BPS;
        uint256 net  = amount - rake;
        freeTreasury[w.token] += rake;
        w.pot                 += net;

        if (contributed[weekId][msg.sender] == 0) w.entrants += 1;
        contributed[weekId][msg.sender] += net;

        emit Entered(weekId, msg.sender, amount, net, kind);
    }
}
