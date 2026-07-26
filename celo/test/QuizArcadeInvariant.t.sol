// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {QuizArcade} from "../src/QuizArcade.sol";
import {MockERC20} from "./MockERC20.sol";

/// @dev Drives random start/settle/cancel sequences against one v2 arcade instance.
///      All calls are wrapped in try/catch so expected reverts (insolvency, double-settle,
///      not-yet-expired) don't abort the invariant run.
contract Handler is Test {
    // v2 Settlement typehash includes `address token`.
    bytes32 internal constant SETTLEMENT_TYPEHASH =
        keccak256("Settlement(bytes32 sessionId,uint256 multiplierBp,address token)");

    QuizArcade internal arcade;
    MockERC20  internal token;
    uint256    internal signerPk;
    bytes32[]  public  sessionIds;
    uint256    internal counter;

    constructor(QuizArcade _arcade, MockERC20 _token, uint256 _signerPk) {
        arcade   = _arcade;
        token    = _token;
        signerPk = _signerPk;
    }

    function _domainSeparator() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256(
                    "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
                ),
                keccak256(bytes("QuizArcade")),
                keccak256(bytes("2")),  // v2 domain version
                block.chainid,
                address(arcade)
            )
        );
    }

    function _sign(bytes32 sessionId, uint256 multiplierBp) internal view returns (bytes memory) {
        bytes32 structHash = keccak256(
            abi.encode(SETTLEMENT_TYPEHASH, sessionId, multiplierBp, address(token))
        );
        bytes32 digest = MessageHashUtils.toTypedDataHash(_domainSeparator(), structHash);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerPk, digest);
        return abi.encodePacked(r, s, v);
    }

    function startSession(uint256 stakeSeed, uint8 roundsSeed) public {
        uint8   rounds = uint8(bound(roundsSeed, 1, arcade.maxRoundsCap()));
        uint256 stake  = bound(stakeSeed, 1e18, arcade.maxStake(address(token)));
        token.mint(address(this), stake);
        token.approve(address(arcade), stake);
        bytes32 sid = keccak256(abi.encode("handler", counter++));
        // v2 startSession: (sessionId, token, stake, maxRounds)
        try arcade.startSession(sid, address(token), stake, rounds) {
            sessionIds.push(sid);
        } catch {}
    }

    function settle(uint256 idx, uint256 mulSeed) public {
        if (sessionIds.length == 0) return;
        bytes32 sid = sessionIds[bound(idx, 0, sessionIds.length - 1)];
        QuizArcade.Session memory s = arcade.getSession(sid);
        if (s.settled) return;
        uint256 maxMul = arcade.BPS() + arcade.STEP_BPS() * s.maxRounds;
        uint256 mul    = bound(mulSeed, 0, maxMul);
        try arcade.settle(sid, mul, _sign(sid, mul)) {} catch {}
    }

    function cancel(uint256 idx) public {
        if (sessionIds.length == 0) return;
        bytes32 sid = sessionIds[bound(idx, 0, sessionIds.length - 1)];
        vm.warp(block.timestamp + arcade.sessionTtl() + 1);
        try arcade.cancelExpired(sid) {} catch {}
    }
}

contract QuizArcadeInvariantTest is Test {
    QuizArcade internal arcade;
    MockERC20  internal token;
    Handler    internal handler;

    address internal owner    = makeAddr("owner");
    uint256 internal signerPk = 0xA11CE;

    function setUp() public {
        token = new MockERC20();

        // v2 constructor: (owner, signer, rakeBps, maxRoundsCap, sessionTtl)
        arcade = new QuizArcade(owner, vm.addr(signerPk), 300, 20, 1 hours);

        // Enable token and seed the payout pool.
        vm.startPrank(owner);
        arcade.setMaxStake(address(token), 5e18);
        arcade.enableToken(address(token), true);

        token.mint(owner, 1_000_000e18);
        token.approve(address(arcade), type(uint256).max);
        arcade.fundPool(address(token), 1_000_000e18);
        vm.stopPrank();

        handler = new Handler(arcade, token, signerPk);
        targetContract(address(handler));
    }

    /// @notice The contract must always hold at least the tokens locked for active sessions.
    function invariant_NeverInsolvent() public view {
        assertGe(
            token.balanceOf(address(arcade)),
            arcade.lockedForSessions(address(token))
        );
    }

    /// @notice payoutPool() must never underflow or revert.
    function invariant_PayoutPoolComputable() public view {
        arcade.payoutPool(address(token));
    }

    /// @notice freeTreasury() must never underflow or revert.
    function invariant_FreeTreasuryComputable() public view {
        arcade.freeTreasury(address(token));
    }
}
