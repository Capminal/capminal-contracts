// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Fixture} from "./helpers/Fixture.sol";
import {IScapStaking} from "@capu/interfaces/IScapStaking.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

/// @dev redeemOrphanedBacking lets ONE admin-designated wallet burn its CAPU and take the CAP
///      backing of minters who sold their CAPU instead of burning it. It must only ever take the
///      part of a lock that the minter's remaining CAPU cannot redeem, keep their reward, leave
///      every other balance whole, and work exactly once.
contract OrphanRedemptionTest is Fixture {
    address internal lp = makeAddr("lp-wallet");
    address internal carol = makeAddr("carol"); // plain staker, never mints
    address internal dave = makeAddr("dave"); // unbonding staker

    uint256 internal aliceLocked;
    uint256 internal aliceMinted;
    uint256 internal bobLocked;
    uint256 internal bobMinted;

    function setUp() public {
        _deployStack();
        _fund(alice, 1_000_000e18);
        _fund(bob, 1_000_000e18);
        _fund(carol, 500_000e18);
        _fund(dave, 300_000e18);

        // alice: mints, then sells ALL her CAPU (it ends up in the LP wallet).
        vm.startPrank(alice);
        staking.stake(1_000_000e18);
        aliceMinted = staking.lockAndMintCapu(800_000e18, 0);
        IERC20(address(capu)).transfer(lp, aliceMinted);
        vm.stopPrank();
        aliceLocked = 800_000e18;

        // bob: mints, sells 60% and keeps 40%.
        vm.startPrank(bob);
        staking.stake(1_000_000e18);
        bobMinted = staking.lockAndMintCapu(600_000e18, 0);
        IERC20(address(capu)).transfer(lp, bobMinted * 60 / 100);
        vm.stopPrank();
        bobLocked = 600_000e18;

        vm.prank(carol);
        staking.stake(500_000e18);

        vm.startPrank(dave);
        staking.stake(300_000e18);
        staking.initiateUnstake(300_000e18);
        vm.stopPrank();
    }

    /// @dev Designates `r` and approves the default list (alice, bob).
    function _setRedeemer(address r) internal {
        _setRedeemer(r, _minters());
    }

    function _setRedeemer(address r, address[] memory m) internal {
        vm.prank(admin);
        staking.setOrphanRedeemer(r, keccak256(abi.encode(m)));
    }

    function _minters() internal view returns (address[] memory m) {
        m = new address[](2);
        m[0] = alice;
        m[1] = bob;
    }

    function _owed() internal view returns (uint256 total) {
        (uint256 daveUnbonding,) = staking.unbondingOf(dave);
        total = staking.totalSupply() + daveUnbonding + staking.earned(alice) + staking.earned(bob)
            + staking.earned(carol) + staking.earned(dave);
    }

    // ---------- access ----------

    function test_OnlyAdminCanSetOrphanRedeemer() public {
        bytes32 adminRole = staking.DEFAULT_ADMIN_ROLE();
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, alice, adminRole)
        );
        staking.setOrphanRedeemer(alice, bytes32(0));

        bytes32 h = keccak256(abi.encode(_minters()));
        vm.prank(admin);
        vm.expectEmit(address(staking));
        emit IScapStaking.OrphanRedeemerUpdated(address(0), lp, h);
        staking.setOrphanRedeemer(lp, h);
        assertEq(staking.orphanRedeemer(), lp);
        assertEq(staking.orphanMintersHash(), h);

        // Closing clears the approved list too.
        vm.prank(admin);
        staking.setOrphanRedeemer(address(0), h);
        assertEq(staking.orphanRedeemer(), address(0));
        assertEq(staking.orphanMintersHash(), bytes32(0));
    }

    function test_ClosedByDefault() public {
        assertEq(staking.orphanRedeemer(), address(0));
        vm.prank(lp);
        vm.expectRevert(IScapStaking.NotOrphanRedeemer.selector);
        staking.redeemOrphanedBacking(_minters(), 0);
    }

    function test_OnlyTheRedeemerCanCall() public {
        _setRedeemer(lp);
        vm.prank(alice);
        vm.expectRevert(IScapStaking.NotOrphanRedeemer.selector);
        staking.redeemOrphanedBacking(_minters(), 0);
    }

    // ---------- the view ----------

    function test_OrphanedBackingOf() public view {
        (uint256 scapA, uint256 capuA) = staking.orphanedBackingOf(alice);
        assertEq(scapA, aliceLocked, "fully sold: whole lock is orphaned");
        assertEq(capuA, aliceMinted);

        uint256 bobHeld = bobMinted - bobMinted * 60 / 100;
        uint256 kept = (bobLocked * bobHeld + bobMinted - 1) / bobMinted; // ceil
        (uint256 scapB, uint256 capuB) = staking.orphanedBackingOf(bob);
        assertEq(scapB, bobLocked - kept);
        assertEq(capuB, bobMinted - bobHeld);

        (uint256 scapC, uint256 capuC) = staking.orphanedBackingOf(carol);
        assertEq(scapC + capuC, 0, "non-minter has nothing orphaned");
    }

    function test_CapuStakedOrCoolingOnCapuCountsAsHeld() public {
        // bob stakes his remaining CAPU on Capu, then starts cooling half of it: both still count.
        uint256 bobHeld = IERC20(address(capu)).balanceOf(bob);
        (uint256 before,) = staking.orphanedBackingOf(bob);
        vm.startPrank(bob);
        capu.stake(bobHeld);
        capu.initiateUnstake(bobHeld / 2);
        vm.stopPrank();
        (uint256 afterStake,) = staking.orphanedBackingOf(bob);
        assertEq(afterStake, before, "CAPU on Capu must protect the backing");
    }

    // ---------- the redemption ----------

    function test_RedeemReleasesOnlyOrphanedBackingAndBurnsAllCapu() public {
        (uint256 orphanA,) = staking.orphanedBackingOf(alice);
        (uint256 orphanB, uint256 capuOrphanB) = staking.orphanedBackingOf(bob);
        uint256 lpCapu = IERC20(address(capu)).balanceOf(lp);
        uint256 bobScapBefore = staking.balanceOf(bob);
        uint256 capuSupplyBefore = IERC20(address(capu)).totalSupply();

        _setRedeemer(lp);
        vm.prank(lp);
        vm.expectEmit(address(staking));
        emit IScapStaking.OrphanedBackingRedeemed(lp, alice, aliceMinted, orphanA);
        (uint256 burned, uint256 released) = staking.redeemOrphanedBacking(_minters(), orphanA + orphanB);

        assertEq(burned, lpCapu, "caller's whole CAPU balance is burned");
        assertEq(IERC20(address(capu)).balanceOf(lp), 0);
        assertEq(IERC20(address(capu)).totalSupply(), capuSupplyBefore - lpCapu);
        assertEq(released, orphanA + orphanB);
        assertEq(cap.balanceOf(lp), released, "CAP not delivered");

        // alice: lock and debt cleared, her free sCAP untouched.
        assertEq(staking.lockedScap(alice), 0);
        assertEq(staking.mintedCapuOf(alice), 0);
        assertEq(staking.balanceOf(alice), 1_000_000e18 - aliceLocked);

        // bob: keeps exactly what his remaining CAPU redeems.
        assertEq(staking.mintedCapuOf(bob), bobMinted - capuOrphanB);
        assertEq(staking.lockedScap(bob), bobLocked - orphanB);
        assertEq(staking.balanceOf(bob), bobScapBefore - orphanB);

        assertEq(staking.orphanRedeemer(), address(0), "redeemer must be cleared");
        assertGe(cap.balanceOf(address(staking)), _owed(), "insolvent after redemption");
    }

    function test_PartialHolderCanStillBurnForTheBackingTheyKept() public {
        _setRedeemer(lp);
        vm.prank(lp);
        staking.redeemOrphanedBacking(_minters(), 0);

        uint256 held = IERC20(address(capu)).balanceOf(bob);
        uint256 kept = staking.lockedScap(bob);
        vm.prank(bob);
        uint256 unlocked = staking.burnAndUnlockScap(held);
        assertEq(unlocked, kept, "bob's remaining CAPU must still free all he kept");
        assertEq(staking.lockedScap(bob), 0);
    }

    function test_EveryOtherBalanceStaysRedeemable() public {
        _setRedeemer(lp);
        vm.prank(lp);
        staking.redeemOrphanedBacking(_minters(), 0);

        // dave finalises his unbonding.
        skip(DEFAULT_UNBONDING + 1);
        vm.prank(dave);
        staking.finalizeUnstake();
        assertEq(cap.balanceOf(dave), 300_000e18);

        // carol and alice exit their free sCAP.
        vm.prank(carol);
        staking.initiateUnstake(500_000e18);
        vm.prank(alice);
        staking.initiateUnstake(1_000_000e18 - aliceLocked);
        skip(DEFAULT_UNBONDING + 1);
        vm.prank(carol);
        staking.finalizeUnstake();
        vm.prank(alice);
        staking.finalizeUnstake();
        assertEq(cap.balanceOf(carol), 500_000e18);
        assertEq(cap.balanceOf(alice), 1_000_000e18 - aliceLocked);
    }

    function test_OrphanedMinterKeepsAccruedReward() public {
        cap.mint(admin, 70_000e18);
        vm.startPrank(admin);
        cap.approve(address(staking), type(uint256).max);
        staking.notifyRewardAmount(70_000e18);
        vm.stopPrank();
        skip(3 days);

        uint256 earnedA = staking.earned(alice);
        assertGt(earnedA, 0);

        _setRedeemer(lp);
        vm.prank(lp);
        staking.redeemOrphanedBacking(_minters(), 0);
        assertEq(staking.earned(alice), earnedA, "reward lost at redemption");

        vm.prank(alice);
        assertEq(staking.claim(), earnedA);

        // From now on alice only earns on the sCAP she still has.
        skip(1 days);
        assertGt(staking.earned(alice), 0);
        assertGe(cap.balanceOf(address(staking)), _owed(), "insolvent after reward + redemption");
    }

    function test_IsOneShot() public {
        _setRedeemer(lp);
        vm.prank(lp);
        staking.redeemOrphanedBacking(_minters(), 0);

        vm.prank(lp);
        vm.expectRevert(IScapStaking.NotOrphanRedeemer.selector);
        staking.redeemOrphanedBacking(_minters(), 0);
    }

    function test_CannotBeReopenedAfterARedemption() public {
        _setRedeemer(lp);
        vm.prank(lp);
        staking.redeemOrphanedBacking(_minters(), 0);
        assertTrue(staking.orphanRedemptionDone());
        assertEq(staking.orphanMintersHash(), bytes32(0));

        // Not even the admin can designate a redeemer again.
        vm.prank(admin);
        vm.expectRevert(IScapStaking.OrphanRedemptionClosed.selector);
        staking.setOrphanRedeemer(lp, keccak256(abi.encode(_minters())));
        vm.prank(admin);
        vm.expectRevert(IScapStaking.OrphanRedemptionClosed.selector);
        staking.setOrphanRedeemer(address(0), bytes32(0));
    }

    function test_RedeemerCannotUseAnotherMinterList() public {
        _setRedeemer(lp); // admin approved [alice, bob]

        // A different set: only alice.
        address[] memory m = new address[](1);
        m[0] = alice;
        vm.prank(lp);
        vm.expectRevert(IScapStaking.OrphanMintersMismatch.selector);
        staking.redeemOrphanedBacking(m, 0);

        // An extra minter appended.
        m = new address[](3);
        m[0] = alice;
        m[1] = bob;
        m[2] = carol;
        vm.prank(lp);
        vm.expectRevert(IScapStaking.OrphanMintersMismatch.selector);
        staking.redeemOrphanedBacking(m, 0);

        // Same set, different order.
        m = new address[](2);
        m[0] = bob;
        m[1] = alice;
        vm.prank(lp);
        vm.expectRevert(IScapStaking.OrphanMintersMismatch.selector);
        staking.redeemOrphanedBacking(m, 0);

        // Nothing moved and the redemption is still open for the approved list.
        assertEq(staking.lockedScap(alice), aliceLocked);
        assertFalse(staking.orphanRedemptionDone());
        vm.prank(lp);
        staking.redeemOrphanedBacking(_minters(), 0);
    }

    function test_DuplicatesAndNonMintersAreSkipped() public {
        (uint256 orphanA,) = staking.orphanedBackingOf(alice);
        address[] memory m = new address[](3);
        m[0] = alice;
        m[1] = carol;
        m[2] = alice;
        _setRedeemer(lp, m);
        vm.prank(lp);
        (, uint256 released) = staking.redeemOrphanedBacking(m, 0);
        assertEq(released, orphanA, "alice taken twice or carol touched");
        assertEq(staking.balanceOf(carol), 500_000e18);
    }

    // ---------- guards ----------

    function test_RevertsWhenNothingOrphaned() public {
        address[] memory m = new address[](1);
        m[0] = carol;
        _setRedeemer(lp, m);
        vm.prank(lp);
        vm.expectRevert(IScapStaking.NothingOrphaned.selector);
        staking.redeemOrphanedBacking(m, 0);
    }

    function test_RevertsBelowMinCapOut() public {
        (uint256 orphanA,) = staking.orphanedBackingOf(alice);
        (uint256 orphanB,) = staking.orphanedBackingOf(bob);
        _setRedeemer(lp);
        vm.prank(lp);
        vm.expectRevert(
            abi.encodeWithSelector(IScapStaking.InsufficientCapOut.selector, orphanA + orphanB, orphanA + orphanB + 1)
        );
        staking.redeemOrphanedBacking(_minters(), orphanA + orphanB + 1);
    }

    function test_RevertsWhenRedeemerHasNoCapu() public {
        _setRedeemer(carol);
        vm.prank(carol);
        vm.expectRevert(IScapStaking.ZeroAmount.selector);
        staking.redeemOrphanedBacking(_minters(), 0);
    }

    function test_RedeemerCannotListItself() public {
        address[] memory m = new address[](1);
        m[0] = lp;
        _setRedeemer(lp, m);
        vm.prank(lp);
        vm.expectRevert(abi.encodeWithSelector(IScapStaking.InvalidMinter.selector, lp));
        staking.redeemOrphanedBacking(m, 0);
    }

    function test_BlockedWhilePaused() public {
        _setRedeemer(lp);
        vm.prank(admin);
        staking.pause();
        vm.prank(lp);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        staking.redeemOrphanedBacking(_minters(), 0);
    }

    // ---------- fuzz: kept + released == locked, and kept always covers the remaining CAPU ----------

    function testFuzz_SplitIsExactAndCoversRemainingCapu(uint256 soldBps) public {
        soldBps = bound(soldBps, 1, 10_000);
        address eve = makeAddr("eve");
        _fund(eve, 777_777e18);
        vm.startPrank(eve);
        staking.stake(777_777e18);
        uint256 minted = staking.lockAndMintCapu(777_777e18, 0);
        uint256 sold = minted * soldBps / 10_000;
        if (sold == 0) sold = 1;
        IERC20(address(capu)).transfer(lp, sold);
        vm.stopPrank();

        address[] memory m = new address[](1);
        m[0] = eve;
        _setRedeemer(lp, m);
        vm.prank(lp);
        (, uint256 released) = staking.redeemOrphanedBacking(m, 0);

        uint256 kept = staking.lockedScap(eve);
        assertEq(kept + released, 777_777e18, "split does not add up");

        uint256 held = IERC20(address(capu)).balanceOf(eve);
        if (held > 0) {
            vm.prank(eve);
            assertEq(staking.burnAndUnlockScap(held), kept, "remaining CAPU cannot free what was kept");
        } else {
            assertEq(kept, 0);
        }
        assertGe(cap.balanceOf(address(staking)), staking.totalSupply(), "sCAP no longer fully backed");
    }
}
