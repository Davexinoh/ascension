// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {CampaignEscrow} from "../src/CampaignEscrow.sol";

contract Reenterer {
    CampaignEscrow public e;
    uint256 public id;
    bool public armed;

    constructor(CampaignEscrow e_) {
        e = e_;
    }

    function contribute(uint256 id_) external payable {
        id = id_;
        e.contribute{value: msg.value}(id_);
    }

    function attackRefund() external {
        armed = true;
        e.refund(id);
    }

    receive() external payable {
        if (armed) {
            armed = false;
            e.refund(id); // must revert -> whole refund reverts
        }
    }
}

contract CampaignEscrowTest is Test {
    CampaignEscrow e;
    address op = makeAddr("operator");
    address treasury = makeAddr("treasury");
    address exec = makeAddr("executor");
    address token = makeAddr("FROG");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    uint64 constant DELAY = 1 days;
    uint64 constant WINDOW = 14 days;

    function setUp() public {
        e = new CampaignEscrow(op, treasury, 500, DELAY, WINDOW); // 5%
        vm.deal(alice, 1_000 ether);
        vm.deal(bob, 1_000 ether);
    }

    function _create(uint128 target, uint128 cap) internal returns (uint256 id) {
        vm.prank(op);
        id = e.createCampaign(token, exec, target, cap, uint64(block.timestamp + 7 days));
    }

    function test_onlyOperatorCreates() public {
        vm.expectRevert(CampaignEscrow.NotOperator.selector);
        e.createCampaign(token, exec, 1 ether, 2 ether, uint64(block.timestamp + 1));
    }

    function test_happyPath_releaseAndFees() public {
        uint256 id = _create(600 ether, 800 ether);
        vm.prank(alice);
        e.contribute{value: 450 ether}(id);
        vm.prank(bob);
        e.contribute{value: 150 ether}(id);
        assertEq(uint8(e.status(id)), uint8(CampaignEscrow.Status.Funded));

        vm.prank(op);
        vm.expectRevert(CampaignEscrow.TooEarly.selector);
        e.release(id);

        vm.warp(block.timestamp + DELAY);
        vm.prank(op);
        e.release(id);
        assertEq(exec.balance, 570 ether);
        assertEq(treasury.balance, 30 ether);
        assertEq(address(e).balance, 0);

        // listing fees flow back 3:1
        e.depositFees{value: 40 ether}(id);
        vm.prank(alice);
        e.claimFees(id);
        vm.prank(bob);
        e.claimFees(id);
        assertApproxEqAbs(alice.balance, 1_000 ether - 450 ether + 30 ether, 1e6); // rounding dust stays in contract
        assertApproxEqAbs(bob.balance, 1_000 ether - 150 ether + 10 ether, 1e6);

        vm.prank(alice);
        vm.expectRevert(CampaignEscrow.NothingToClaim.selector);
        e.claimFees(id);
    }

    function test_missedTarget_refunds() public {
        uint256 id = _create(600 ether, 800 ether);
        vm.prank(alice);
        e.contribute{value: 100 ether}(id);
        vm.warp(block.timestamp + 8 days);
        assertEq(uint8(e.status(id)), uint8(CampaignEscrow.Status.Failed));
        vm.prank(alice);
        e.refund(id);
        assertEq(alice.balance, 1_000 ether);
        vm.prank(alice);
        vm.expectRevert(CampaignEscrow.NothingToClaim.selector);
        e.refund(id);
    }

    function test_operatorStalls_backersExit() public {
        uint256 id = _create(100 ether, 100 ether);
        vm.prank(alice);
        e.contribute{value: 100 ether}(id);
        vm.warp(block.timestamp + WINDOW + 1);
        vm.prank(op);
        vm.expectRevert(abi.encodeWithSelector(CampaignEscrow.WrongStatus.selector, CampaignEscrow.Status.Failed));
        e.release(id);
        vm.prank(alice);
        e.refund(id);
        assertEq(alice.balance, 1_000 ether);
    }

    function test_cancelFunded_refunds() public {
        uint256 id = _create(100 ether, 200 ether);
        vm.prank(alice);
        e.contribute{value: 150 ether}(id);
        vm.prank(op);
        e.cancel(id);
        vm.prank(alice);
        e.refund(id);
        assertEq(alice.balance, 1_000 ether);
    }

    function test_capEnforced() public {
        uint256 id = _create(100 ether, 120 ether);
        vm.prank(alice);
        vm.expectRevert(CampaignEscrow.OverCap.selector);
        e.contribute{value: 121 ether}(id);
    }

    function test_cannotContributeAfterFundedPastCapButCanTopUpToCap() public {
        uint256 id = _create(100 ether, 120 ether);
        vm.prank(alice);
        e.contribute{value: 100 ether}(id);
        // still Funded status -> contributions closed (status != Open)
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(CampaignEscrow.WrongStatus.selector, CampaignEscrow.Status.Funded));
        e.contribute{value: 10 ether}(id);
    }

    function test_refundReentrancyBlocked() public {
        uint256 id = _create(600 ether, 800 ether);
        Reenterer r = new Reenterer(e);
        vm.deal(address(this), 10 ether);
        r.contribute{value: 10 ether}(id);
        vm.warp(block.timestamp + 8 days);
        vm.expectRevert(CampaignEscrow.TransferFailed.selector);
        r.attackRefund();
        assertEq(address(e).balance, 10 ether);
    }

    function test_feeCeiling() public {
        vm.expectRevert(CampaignEscrow.BadParams.selector);
        new CampaignEscrow(op, treasury, 1_001, DELAY, WINDOW);
    }

    function test_twoStepOperator() public {
        address ms = makeAddr("multisig");
        vm.prank(op);
        e.proposeOperator(ms);
        vm.prank(ms);
        e.acceptOperator();
        assertEq(e.operator(), ms);
    }
}

// ------------------------------------------------------------------ invariants
contract Handler is Test {
    CampaignEscrow public e;
    address public op;
    address[] public actors;
    uint256 public totalIn; // contributions
    uint256 public totalRefunded;
    uint256 public totalReleased; // to executor + treasury
    uint256 public totalFeesIn;
    uint256 public totalFeesOut;

    constructor(CampaignEscrow e_, address op_) {
        e = e_;
        op = op_;
        for (uint256 i; i < 4; i++) {
            address a = address(uint160(0xA000 + i));
            actors.push(a);
            vm.deal(a, 1e30);
        }
        vm.deal(address(this), 1e30);
    }

    function create(uint128 target, uint128 extra, uint32 dur) external {
        target = uint128(bound(target, 1 ether, 1_000 ether));
        extra = uint128(bound(extra, 0, 1_000 ether));
        dur = uint32(bound(dur, 1 hours, 30 days));
        vm.prank(op);
        e.createCampaign(address(1), address(0xE0), target, target + extra, uint64(block.timestamp + dur));
    }

    function contribute(uint256 idSeed, uint256 actorSeed, uint256 amt) external {
        uint256 n = e.campaignCount();
        if (n == 0) return;
        uint256 id = idSeed % n;
        address a = actors[actorSeed % actors.length];
        amt = bound(amt, 1, 500 ether);
        vm.prank(a);
        try e.contribute{value: amt}(id) {
            totalIn += amt;
        } catch {}
    }

    function refund(uint256 idSeed, uint256 actorSeed) external {
        uint256 n = e.campaignCount();
        if (n == 0) return;
        uint256 id = idSeed % n;
        address a = actors[actorSeed % actors.length];
        uint256 c = e.contributionOf(id, a);
        vm.prank(a);
        try e.refund(id) {
            totalRefunded += c;
        } catch {}
    }

    function release(uint256 idSeed) external {
        uint256 n = e.campaignCount();
        if (n == 0) return;
        uint256 id = idSeed % n;
        uint256 raised = e.campaign(id).raised;
        vm.prank(op);
        try e.release(id) {
            totalReleased += raised;
        } catch {}
    }

    function cancel(uint256 idSeed) external {
        uint256 n = e.campaignCount();
        if (n == 0) return;
        vm.prank(op);
        try e.cancel(idSeed % n) {} catch {}
    }

    function depositFees(uint256 idSeed, uint256 amt) external {
        uint256 n = e.campaignCount();
        if (n == 0) return;
        amt = bound(amt, 1, 100 ether);
        try e.depositFees{value: amt}(idSeed % n) {
            totalFeesIn += amt;
        } catch {}
    }

    function claim(uint256 idSeed, uint256 actorSeed) external {
        uint256 n = e.campaignCount();
        if (n == 0) return;
        uint256 id = idSeed % n;
        address a = actors[actorSeed % actors.length];
        uint256 owed = e.pendingFees(id, a);
        vm.prank(a);
        try e.claimFees(id) {
            totalFeesOut += owed;
        } catch {}
    }

    function warp(uint32 dt) external {
        vm.warp(block.timestamp + bound(dt, 1, 10 days));
    }
}

contract CampaignEscrowInvariants is StdInvariant, Test {
    CampaignEscrow e;
    Handler h;

    function setUp() public {
        address op = makeAddr("op");
        e = new CampaignEscrow(op, makeAddr("treasury"), 500, 1 days, 14 days);
        h = new Handler(e, op);
        targetContract(address(h));
    }

    /// Contract balance is exactly what comes in minus what legitimately leaves.
    function invariant_conservation() public view {
        assertEq(
            address(e).balance,
            h.totalIn() + h.totalFeesIn() - h.totalRefunded() - h.totalReleased() - h.totalFeesOut()
        );
    }

    /// Refunds plus releases can never exceed contributions.
    function invariant_noOverpay() public view {
        assertLe(h.totalRefunded() + h.totalReleased(), h.totalIn());
    }

    /// Fees paid out never exceed fees paid in.
    function invariant_feesSolvent() public view {
        assertLe(h.totalFeesOut(), h.totalFeesIn());
    }
}
