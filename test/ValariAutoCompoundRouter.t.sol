// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ValariRouterV3} from "../src/ValariRouterV3.sol";
import {ValariAutoCompoundRouter} from "../src/ValariAutoCompoundRouter.sol";
import {
    ApproveHookToken,
    PoolDonor,
    StickySenderToken,
    ValariRouterV3Fixture
} from "./ValariRouterV3.t.sol";

contract SenderRestrictedStock is ERC20 {
    error SenderBlocked(address sender);

    address private blockedSender;

    constructor() ERC20("Restricted stock", "RST") {}

    function mint(address recipient, uint256 amount) external {
        _mint(recipient, amount);
    }

    function setBlockedSender(address sender) external {
        blockedSender = sender;
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (from != address(0) && from == blockedSender) revert SenderBlocked(from);
        super._update(from, to, amount);
    }
}

contract ValariAutoCompoundRouterTest is ValariRouterV3Fixture {
    ValariAutoCompoundRouter internal compoundRouter;
    address internal keeper = makeAddr("keeper");
    address internal rotatedKeeper = makeAddr("rotated keeper");

    function _deployRouter(PoolKey[] memory pools) internal override returns (ValariRouterV3) {
        compoundRouter = new ValariAutoCompoundRouter(
            positionManager, stateView, address(token0), pools, keeper
        );
        compoundRouter.setDepositsDisabled(poolId, false);
        return compoundRouter;
    }

    function _donate(uint256 amount0, uint256 amount1) internal {
        manager.unlock(abi.encode(true, false, amount0, amount1));
    }

    function _params() internal view returns (ValariAutoCompoundRouter.CompoundParams memory) {
        return ValariAutoCompoundRouter.CompoundParams({
            amount0Max: BUDGET,
            amount1Max: BUDGET,
            minLiquidity: 1,
            sqrtPriceMinX96: SQRT_ONE,
            sqrtPriceMaxX96: SQRT_ONE,
            deadline: block.timestamp
        });
    }

    function _openDefault(address depositor) internal returns (uint256 tokenId) {
        vm.prank(depositor);
        (tokenId,,,) = compoundRouter.openPositionWithAutoCompound(
            poolId, BUDGET, BUDGET, -600, 600, 1, SQRT_ONE, SQRT_ONE, block.timestamp
        );
    }

    function _assertBacking() internal view {
        assertEq(
            token0.balanceOf(address(router)),
            router.totalClaimableCommission(address(token0))
                + compoundRouter.totalCompoundReserve(address(token0))
        );
        assertEq(
            token1.balanceOf(address(router)),
            router.totalClaimableCommission(address(token1))
                + compoundRouter.totalCompoundReserve(address(token1))
        );
    }

    function testDeploymentStartsWithInitialPoolsClosedAndKeeperDisabled() public {
        PoolKey[] memory pools = new PoolKey[](1);
        pools[0] = key;
        ValariAutoCompoundRouter unopened = new ValariAutoCompoundRouter(
            positionManager, stateView, address(token0), pools, address(0)
        );
        assertTrue(unopened.depositsDisabled(poolId));
        assertEq(unopened.keeper(), address(0));

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ValariRouterV3.DepositsDisabled.selector, poolId));
        unopened.openPosition(
            poolId, BUDGET, BUDGET, -600, 600, 1, SQRT_ONE, SQRT_ONE, block.timestamp
        );
    }

    function testManualAndOptedInPositionsCoexistWithIndependentConsent() public {
        (uint256 manual,,,) = _open(alice, BUDGET, BUDGET, -600, 600);
        uint256 automatic = _openDefault(alice);
        assertFalse(compoundRouter.positionKeeperOptedIn(manual));
        assertTrue(compoundRouter.positionKeeperOptedIn(automatic));
        assertEq(router.getPosition(manual).depositor, alice);
        assertEq(router.getPosition(automatic).depositor, alice);
        _donate(4 ether, 4 ether);
        vm.startPrank(keeper);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        compoundRouter.collectCompoundFees(manual, block.timestamp);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        compoundRouter.compoundFees(manual, _params());
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        compoundRouter.addLiquidity(manual, _params());
        assertGt(compoundRouter.compoundFees(automatic, _params()), 0);
        vm.stopPrank();
        vm.prank(alice);
        assertGt(router.collectFees(manual, block.timestamp).amount0, 0);
        vm.prank(alice);
        compoundRouter.setPositionKeeperEnabled(manual, true);
        assertTrue(compoundRouter.positionKeeperOptedIn(manual));
        compoundRouter.setKeeper(address(0));
        (,, bool active) = compoundRouter.getCompoundReserve(manual);
        assertFalse(active);
        assertTrue(compoundRouter.positionKeeperOptedIn(manual));
        vm.prank(alice);
        compoundRouter.setPositionKeeperEnabled(manual, false);
        compoundRouter.setKeeper(rotatedKeeper);
        assertFalse(compoundRouter.positionKeeperOptedIn(manual));
        assertTrue(compoundRouter.positionKeeperOptedIn(automatic));
        vm.prank(alice);
        router.exitPosition(manual, 0, 0, block.timestamp);
        vm.prank(alice);
        vm.expectRevert(ValariRouterV3.PositionClosed.selector);
        compoundRouter.setPositionKeeperEnabled(manual, true);
        _assertBacking();
    }

    function testNoKeeperAllowsOnlyManualOpeningAndRevertsOptInAtomically() public {
        compoundRouter.setKeeper(address(0));
        (uint256 manual,,,) = _open(alice, BUDGET, BUDGET, -600, 600);
        uint256 beforeBalance = token0.balanceOf(alice);
        uint256 beforeId = positionManager.nextTokenId();
        vm.startPrank(alice);
        vm.expectRevert(ValariAutoCompoundRouter.InvalidKeeper.selector);
        compoundRouter.setPositionKeeperEnabled(manual, true);
        vm.expectRevert(ValariAutoCompoundRouter.InvalidKeeper.selector);
        compoundRouter.openPositionWithAutoCompound(
            poolId, BUDGET, BUDGET, -600, 600, 1, SQRT_ONE, SQRT_ONE, block.timestamp
        );
        vm.stopPrank();
        assertEq(token0.balanceOf(alice), beforeBalance);
        assertEq(positionManager.nextTokenId(), beforeId);
        assertEq(router.depositCount(alice), 1);
        assertFalse(compoundRouter.positionKeeperOptedIn(manual));
        _assertNoAllowances();
    }

    function testAppendedPoolMustBeExplicitlyEnabled() public {
        PoolKey memory second = key;
        second.fee = key.fee + 1;
        manager.initialize(second, SQRT_ONE);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        router.addPool(second);
        bytes32 secondId = router.addPool(second);
        assertTrue(router.depositsDisabled(secondId));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ValariRouterV3.DepositsDisabled.selector, secondId));
        router.openPosition(
            secondId, BUDGET, BUDGET, -600, 600, 1, SQRT_ONE, SQRT_ONE, block.timestamp
        );
        router.setDepositsDisabled(secondId, false);
        vm.prank(alice);
        (uint256 id,,,) = router.openPosition(
            secondId, BUDGET, BUDGET, -600, 600, 1, SQRT_ONE, SQRT_ONE, block.timestamp
        );
        assertFalse(compoundRouter.positionKeeperOptedIn(id));
    }

    function testClosingPoolStopsReinvestmentButPreservesFeeCollectionAndExit() public {
        uint256 id = _openDefault(alice);
        _donate(1 ether, 2 ether);
        vm.prank(keeper);
        ValariRouterV3.Payout memory reserved =
            compoundRouter.collectCompoundFees(id, block.timestamp);
        router.setDepositsDisabled(poolId, true);
        _donate(1 ether, 2 ether);

        ValariAutoCompoundRouter.CompoundParams memory params = _params();
        bytes memory closed =
            abi.encodeWithSelector(ValariRouterV3.DepositsDisabled.selector, poolId);
        (,, bool active) = compoundRouter.getCompoundReserve(id);
        assertFalse(active);
        assertTrue(compoundRouter.positionKeeperOptedIn(id));
        vm.prank(keeper);
        vm.expectRevert(closed);
        compoundRouter.collectCompoundFees(id, block.timestamp);
        vm.prank(keeper);
        vm.expectRevert(closed);
        compoundRouter.compoundFees(id, params);
        vm.prank(alice);
        vm.expectRevert(closed);
        compoundRouter.addLiquidity(id, params);

        vm.startPrank(alice);
        ValariRouterV3.Payout memory collected = router.collectFees(id, block.timestamp);
        assertGt(collected.amount0, 0);
        compoundRouter.withdrawCompoundReserve(id, address(token0), alice, reserved.amount0);
        router.exitPosition(id, 0, 0, block.timestamp);
        vm.stopPrank();
        assertTrue(router.getPosition(id).closed);
        _assertBacking();
    }

    function testStandaloneAddKeepsFreshFeesInReserveThenAtomicCompoundAndExit() public {
        uint256 id = _openDefault(alice);
        _donate(1 ether, 2 ether);
        vm.prank(keeper);
        ValariRouterV3.Payout memory oldFees =
            compoundRouter.collectCompoundFees(id, block.timestamp);
        ValariRouterV3.DepositQuote memory oldQuote = router.previewDeposit(
            poolId, uint128(oldFees.amount0), uint128(oldFees.amount1), -600, 600
        );

        _donate(3 ether, 4 ether);
        ValariRouterV3.PositionView memory pending = router.getPosition(id);
        assertGt(pending.netFees0, 0);
        assertGt(pending.netFees1, 0);
        assertGt(
            router.previewDeposit(
                poolId,
                uint128(oldFees.amount0 + pending.netFees0),
                uint128(oldFees.amount1 + pending.netFees1),
                -600,
                600
            )
            .liquidity,
            oldQuote.liquidity
        );

        // Fresh fees arrive from the PoolManager before settlement of the old reserve.
        uint256 poolBefore0 = token0.balanceOf(address(manager));
        uint256 poolBefore1 = token1.balanceOf(address(manager));
        vm.expectEmit(true, true, false, true, address(router));
        emit ValariAutoCompoundRouter.CompoundLiquidityAdded(
            id, keeper, oldQuote.liquidity, oldQuote.amount0, oldQuote.amount1
        );
        vm.prank(keeper);
        assertEq(compoundRouter.addLiquidity(id, _params()), oldQuote.liquidity);
        assertEq(token0.balanceOf(address(manager)) + pending.fees0, poolBefore0 + oldQuote.amount0);
        assertEq(token1.balanceOf(address(manager)) + pending.fees1, poolBefore1 + oldQuote.amount1);
        (uint256 reserve0, uint256 reserve1,) = compoundRouter.getCompoundReserve(id);
        assertEq(reserve0, oldFees.amount0 + pending.netFees0 - oldQuote.amount0);
        assertEq(reserve1, oldFees.amount1 + pending.netFees1 - oldQuote.amount1);
        assertEq(router.getPosition(id).liquidity, pending.liquidity + oldQuote.liquidity);
        assertEq(router.getPosition(id).fees0, 0);
        assertEq(router.getPosition(id).fees1, 0);
        _assertBacking();

        _donate(2 ether, 2 ether);
        pending = router.getPosition(id);
        ValariRouterV3.DepositQuote memory atomicQuote = router.previewDeposit(
            poolId,
            uint128(reserve0 + pending.netFees0),
            uint128(reserve1 + pending.netFees1),
            -600,
            600
        );
        vm.prank(keeper);
        assertEq(compoundRouter.compoundFees(id, _params()), atomicQuote.liquidity);
        assertEq(router.getPosition(id).liquidity, pending.liquidity + atomicQuote.liquidity);
        (uint256 after0, uint256 after1,) = compoundRouter.getCompoundReserve(id);
        assertEq(after0, reserve0 + pending.netFees0 - atomicQuote.amount0);
        assertEq(after1, reserve1 + pending.netFees1 - atomicQuote.amount1);
        assertEq(token0.balanceOf(alice), INITIAL_BALANCE - pending.amount0Deposited);
        assertEq(token1.balanceOf(alice), INITIAL_BALANCE - pending.amount1Deposited);
        _assertNoAllowances();

        _donate(1 ether, 1 ether);
        ValariRouterV3.PositionView memory beforeExit = router.getPosition(id);
        assertGt(beforeExit.amount0, beforeExit.amount0Deposited);
        assertGt(beforeExit.amount1, beforeExit.amount1Deposited);
        _assertCompoundedExit(id, beforeExit);
    }

    function testCompoundBelowRangeUsesOnlyToken0() public {
        _checkOneSidedCompound(true);
    }

    function testCompoundAboveRangeUsesOnlyToken1() public {
        _checkOneSidedCompound(false);
    }

    function _checkOneSidedCompound(bool zeroForOne) private {
        (uint256 id,,,) = _open(alice, BUDGET, BUDGET, -120, 120);
        vm.prank(alice);
        compoundRouter.setPositionKeeperEnabled(id, true);
        _open(bob, 4 * BUDGET, 4 * BUDGET, -1200, 1200);
        _donate(2 ether, 2 ether);
        manager.unlock(abi.encode(false, zeroForOne, uint256(150 ether), uint256(0)));
        ValariRouterV3.PositionView memory pending = router.getPosition(id);
        assertFalse(pending.inRange);
        assertGt(pending.netFees0, 0);
        assertGt(pending.netFees1, 0);

        ValariAutoCompoundRouter.CompoundParams memory params = _params();
        params.sqrtPriceMinX96 = pending.sqrtPriceX96;
        params.sqrtPriceMaxX96 = pending.sqrtPriceX96;
        params.amount0Max = zeroForOne ? 0 : BUDGET;
        params.amount1Max = zeroForOne ? BUDGET : 0;
        vm.prank(keeper);
        vm.expectRevert(ValariRouterV3.InvalidLiquidity.selector);
        compoundRouter.compoundFees(id, params);
        assertEq(router.getPosition(id).fees0, pending.fees0);
        assertEq(router.getPosition(id).fees1, pending.fees1);
        assertEq(router.totalClaimableCommission(address(token0)), 0);
        assertEq(router.totalClaimableCommission(address(token1)), 0);

        uint128 usable0 = zeroForOne ? uint128(pending.netFees0) : 0;
        uint128 usable1 = zeroForOne ? 0 : uint128(pending.netFees1);
        ValariRouterV3.DepositQuote memory quote =
            router.previewDeposit(poolId, usable0, usable1, -120, 120);
        params.amount0Max = usable0;
        params.amount1Max = usable1;
        params.minLiquidity = quote.liquidity;
        vm.prank(keeper);
        assertEq(compoundRouter.compoundFees(id, params), quote.liquidity);
        (uint256 reserve0, uint256 reserve1,) = compoundRouter.getCompoundReserve(id);
        assertEq(reserve0, pending.netFees0 - quote.amount0);
        assertEq(reserve1, pending.netFees1 - quote.amount1);
        assertEq(zeroForOne ? quote.amount1 : quote.amount0, 0);
        assertGt(zeroForOne ? quote.amount0 : quote.amount1, 0);
        ValariRouterV3.PositionView memory beforeExit = router.getPosition(id);
        assertEq(beforeExit.liquidity, pending.liquidity + quote.liquidity);
        assertGt(
            zeroForOne ? beforeExit.amount0 : beforeExit.amount1,
            zeroForOne ? pending.amount0 : pending.amount1
        );
        assertEq(zeroForOne ? beforeExit.amount1 : beforeExit.amount0, 0);
        _assertCompoundedExit(id, beforeExit);
        _assertNoAllowances();
    }

    function _assertCompoundedExit(uint256 id, ValariRouterV3.PositionView memory beforeExit)
        private
    {
        (uint256 reserve0, uint256 reserve1,) = compoundRouter.getCompoundReserve(id);
        uint256 before0 = token0.balanceOf(alice);
        uint256 before1 = token1.balanceOf(alice);
        vm.prank(alice);
        ValariRouterV3.Payout memory payout = router.exitPosition(
            id, uint128(beforeExit.amount0), uint128(beforeExit.amount1), block.timestamp
        );
        assertEq(payout.principal0, beforeExit.amount0);
        assertEq(payout.principal1, beforeExit.amount1);
        assertEq(payout.fees0, beforeExit.fees0);
        assertEq(payout.fees1, beforeExit.fees1);
        assertEq(payout.amount0, payout.principal0 + payout.fees0 - payout.commission0);
        assertEq(payout.amount1, payout.principal1 + payout.fees1 - payout.commission1);
        assertEq(token0.balanceOf(alice) - before0, payout.amount0);
        assertEq(token1.balanceOf(alice) - before1, payout.amount1);
        ValariRouterV3.PositionView memory closed = router.getPosition(id);
        assertTrue(closed.closed);
        assertFalse(closed.exists);
        assertEq(closed.feesCollected0, beforeExit.feesCollected0 + payout.fees0);
        assertEq(closed.feesCollected1, beforeExit.feesCollected1 + payout.fees1);
        assertEq(closed.commissionAccrued0, closed.feesCollected0 / 10);
        assertEq(closed.commissionAccrued1, closed.feesCollected1 / 10);
        assertEq(router.totalClaimableCommission(address(token0)), closed.commissionAccrued0);
        assertEq(router.totalClaimableCommission(address(token1)), closed.commissionAccrued1);
        (uint256 after0, uint256 after1, bool keeperEnabled) = compoundRouter.getCompoundReserve(id);
        assertEq(after0, reserve0);
        assertEq(after1, reserve1);
        assertFalse(keeperEnabled);
        _assertBacking();
    }

    function testKeeperCannotPayOutOrConfigureAndDepositorControlsDelegation() public {
        uint256 id = _openDefault(alice);
        _donate(1 ether, 2 ether);
        uint256 deadline = block.timestamp;
        ValariAutoCompoundRouter.CompoundParams memory params = _params();
        (,, bool enabled) = compoundRouter.getCompoundReserve(id);
        assertTrue(enabled);

        vm.startPrank(bob);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        compoundRouter.collectCompoundFees(id, deadline);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        compoundRouter.addLiquidity(id, params);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        compoundRouter.compoundFees(id, params);
        vm.stopPrank();

        vm.startPrank(keeper);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        router.collectFees(id, deadline);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        router.collectFeesTo(id, bob, deadline);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        router.exitPositionTo(id, bob, 0, 0, deadline);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        router.ejectPosition(id, bob);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        compoundRouter.withdrawCompoundReserve(id, address(token0), bob, 1);
        vm.expectRevert(ValariRouterV3.InsufficientCommission.selector);
        router.withdrawCommission(address(token0), bob, 1);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        compoundRouter.setPositionKeeperEnabled(id, false);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        compoundRouter.setKeeper(bob);
        vm.stopPrank();

        vm.prank(alice);
        compoundRouter.setPositionKeeperEnabled(id, false);
        compoundRouter.setKeeper(rotatedKeeper);
        vm.prank(rotatedKeeper);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        compoundRouter.collectCompoundFees(id, deadline);

        vm.startPrank(alice);
        ValariRouterV3.Payout memory harvested = compoundRouter.collectCompoundFees(id, deadline);
        assertGt(harvested.amount0, 0);
        assertGt(compoundRouter.addLiquidity(id, params), 0);
        compoundRouter.setPositionKeeperEnabled(id, true);
        vm.stopPrank();

        vm.prank(keeper);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        compoundRouter.collectCompoundFees(id, deadline);
        _donate(1 ether, 2 ether);
        vm.prank(rotatedKeeper);
        assertGt(compoundRouter.compoundFees(id, params), 0);

        compoundRouter.setKeeper(address(0));
        vm.prank(rotatedKeeper);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        compoundRouter.collectCompoundFees(id, deadline);

        vm.expectRevert(ValariAutoCompoundRouter.InvalidKeeper.selector);
        compoundRouter.setKeeper(address(this));
        compoundRouter.setKeeper(rotatedKeeper);
        compoundRouter.transferOwnership(rotatedKeeper);
        vm.prank(rotatedKeeper);
        vm.expectRevert(ValariAutoCompoundRouter.InvalidKeeper.selector);
        compoundRouter.acceptOwnership();
    }

    function testKeeperReinvestsIntoSameNFTAndLeaveDustIsolatedAcrossPositions() public {
        uint256 id = _openDefault(alice);
        uint256 other = _openDefault(bob);
        ValariRouterV3.PositionView memory beforePosition = router.getPosition(id);
        uint256 nextId = positionManager.nextTokenId();
        _donate(1 ether, 3 ether);

        vm.startPrank(keeper);
        ValariRouterV3.Payout memory aliceFees =
            compoundRouter.collectCompoundFees(id, block.timestamp);
        ValariRouterV3.Payout memory bobFees =
            compoundRouter.collectCompoundFees(other, block.timestamp);
        (uint256 bob0, uint256 bob1,) = compoundRouter.getCompoundReserve(other);
        uint128 added = compoundRouter.addLiquidity(id, _params());
        vm.stopPrank();

        ValariRouterV3.PositionView memory afterPosition = router.getPosition(id);
        assertGt(added, 0);
        assertEq(afterPosition.liquidity, beforePosition.liquidity + added);
        assertEq(afterPosition.tokenId, id);
        assertEq(afterPosition.nftOwner, address(router));
        assertEq(afterPosition.poolId, beforePosition.poolId);
        assertEq(afterPosition.tickLower, beforePosition.tickLower);
        assertEq(afterPosition.tickUpper, beforePosition.tickUpper);
        assertEq(afterPosition.sqrtPriceX96, beforePosition.sqrtPriceX96);
        assertEq(afterPosition.amount0Deposited, beforePosition.amount0Deposited);
        assertEq(afterPosition.amount1Deposited, beforePosition.amount1Deposited);
        assertEq(positionManager.nextTokenId(), nextId);
        assertEq(token0.balanceOf(alice), INITIAL_BALANCE - beforePosition.amount0Deposited);
        assertEq(token1.balanceOf(alice), INITIAL_BALANCE - beforePosition.amount1Deposited);

        (uint256 alice0, uint256 alice1,) = compoundRouter.getCompoundReserve(id);
        assertLt(alice0, aliceFees.amount0);
        assertLt(alice1, aliceFees.amount1);
        assertGt(alice1, 0);
        (uint256 afterBob0, uint256 afterBob1,) = compoundRouter.getCompoundReserve(other);
        assertEq(afterBob0, bob0);
        assertEq(afterBob1, bob1);
        assertEq(bob0, bobFees.amount0);
        assertEq(bob1, bobFees.amount1);
        assertEq(
            router.totalClaimableCommission(address(token0)),
            aliceFees.commission0 + bobFees.commission0
        );
        assertEq(
            router.totalClaimableCommission(address(token1)),
            aliceFees.commission1 + bobFees.commission1
        );
        _assertBacking();
        _assertNoAllowances();
    }

    function testFuzzTwoDepositorsKeepSeparateReservesAcrossWithdrawalAndReinvestment(
        uint96 donation0,
        uint96 donation1,
        uint96 withdrawal
    ) public {
        uint256 aliceId = _openDefault(alice);
        uint256 bobId = _openDefault(bob);
        _donate(bound(donation0, 1000, 50 ether), bound(donation1, 1000, 50 ether));
        vm.startPrank(keeper);
        compoundRouter.collectCompoundFees(bobId, block.timestamp);
        compoundRouter.collectCompoundFees(aliceId, block.timestamp);
        vm.stopPrank();
        (uint256 bob0, uint256 bob1,) = compoundRouter.getCompoundReserve(bobId);
        uint256 amount = bound(withdrawal, 1, bob0);
        vm.startPrank(bob);
        compoundRouter.setPositionKeeperEnabled(bobId, false);
        compoundRouter.withdrawCompoundReserve(bobId, address(token0), bob, amount);
        vm.stopPrank();

        vm.startPrank(keeper);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        compoundRouter.compoundFees(bobId, _params());
        assertGt(compoundRouter.compoundFees(aliceId, _params()), 0);
        vm.stopPrank();
        (uint256 alice0, uint256 alice1,) = compoundRouter.getCompoundReserve(aliceId);
        (uint256 remaining0, uint256 remaining1, bool enabled) =
            compoundRouter.getCompoundReserve(bobId);
        assertFalse(enabled);
        assertEq(remaining0, bob0 - amount);
        assertEq(remaining1, bob1);
        assertEq(compoundRouter.totalCompoundReserve(address(token0)), alice0 + remaining0);
        assertEq(compoundRouter.totalCompoundReserve(address(token1)), alice1 + remaining1);
        _assertBacking();
        _assertNoAllowances();
    }

    function testCommissionCarrySharedWithWalletCollectionAndExit() public {
        uint256 id = _openDefault(alice);
        uint256 gross0;
        uint256 gross1;
        uint256 commission0;
        uint256 commission1;
        for (uint256 i; i < 6; ++i) {
            _donate(7, 9);
            vm.prank(alice);
            ValariRouterV3.Payout memory payout = i % 2 == 0
                ? compoundRouter.collectCompoundFees(id, block.timestamp)
                : router.collectFeesTo(id, bob, block.timestamp);
            gross0 += payout.fees0;
            gross1 += payout.fees1;
            commission0 += payout.commission0;
            commission1 += payout.commission1;
            assertEq(commission0, gross0 / 10);
            assertEq(commission1, gross1 / 10);
        }
        (uint256 reserve0, uint256 reserve1,) = compoundRouter.getCompoundReserve(id);
        _donate(7, 9);
        uint256 before0 = token0.balanceOf(bob);
        uint256 before1 = token1.balanceOf(bob);
        vm.prank(alice);
        ValariRouterV3.Payout memory exit = router.exitPositionTo(id, bob, 0, 0, block.timestamp);
        assertEq(token0.balanceOf(bob) - before0, exit.amount0);
        assertEq(token1.balanceOf(bob) - before1, exit.amount1);
        assertGt(exit.principal0, 0);
        assertGt(exit.principal1, 0);
        assertEq(commission0 + exit.commission0, (gross0 + exit.fees0) / 10);
        assertEq(commission1 + exit.commission1, (gross1 + exit.fees1) / 10);
        assertEq(router.getPosition(id).feesCollected0, gross0 + exit.fees0);
        assertEq(router.getPosition(id).feesCollected1, gross1 + exit.fees1);
        assertTrue(router.getPosition(id).closed);

        vm.startPrank(alice);
        vm.expectRevert(ValariRouterV3.InvalidRecipient.selector);
        compoundRouter.withdrawCompoundReserve(
            id, address(token0), address(positionManager), reserve0
        );
        compoundRouter.withdrawCompoundReserve(id, address(token0), bob, reserve0);
        compoundRouter.withdrawCompoundReserve(id, address(token1), bob, reserve1);
        vm.stopPrank();
        assertEq(token0.balanceOf(bob) - before0, exit.amount0 + reserve0);
        assertEq(token1.balanceOf(bob) - before1, exit.amount1 + reserve1);
        _assertBacking();
    }

    function testEjectKeepsReserveWithdrawableEvenWhenWalletCollectionFails() public {
        uint256 id = _openDefault(alice);
        _donate(1 ether, 2 ether);
        vm.prank(keeper);
        ValariRouterV3.Payout memory harvested =
            compoundRouter.collectCompoundFees(id, block.timestamp);
        _donate(1 ether, 2 ether);
        router.setEjectEnabled(poolId, true);
        token0.setBlockedRecipient(address(router), true);

        vm.prank(alice);
        router.ejectPosition(id, alice);
        assertEq(positionManager.ownerOf(id), alice);
        assertTrue(router.getPosition(id).closed);
        uint256 beforeBalance = token0.balanceOf(bob);

        vm.prank(alice);
        compoundRouter.withdrawCompoundReserve(id, address(token0), bob, harvested.amount0);
        assertEq(token0.balanceOf(bob) - beforeBalance, harvested.amount0);
        vm.prank(keeper);
        vm.expectRevert(ValariRouterV3.PositionClosed.selector);
        compoundRouter.collectCompoundFees(id, block.timestamp);
        _assertBacking();
    }

    function testSenderRestrictionAllowsNftRecoveryAndPreservesBlockedCredits() public {
        SenderRestrictedStock stock = new SenderRestrictedStock();
        stock.mint(alice, BUDGET);
        (uint256 id, PoolKey memory stockPool) = _openStock(address(stock));
        bool stockIs0 = Currency.unwrap(stockPool.currency0) == address(stock);
        PoolDonor donor = new PoolDonor(manager);
        stock.mint(address(donor), 2 ether);
        token0.mint(address(donor), 2 ether);
        donor.donate(stockPool, 1 ether, 1 ether);
        vm.prank(keeper);
        ValariRouterV3.Payout memory harvested =
            compoundRouter.collectCompoundFees(id, block.timestamp);
        uint256 stockCredit = stockIs0 ? harvested.amount0 : harvested.amount1;
        uint256 cashCredit = stockIs0 ? harvested.amount1 : harvested.amount0;
        uint256 stockCommission = stockIs0 ? harvested.commission0 : harvested.commission1;
        donor.donate(stockPool, 1 ether, 1 ether);
        ValariRouterV3.PositionView memory pending = router.getPosition(id);
        assertGt(pending.fees0, 0);
        assertGt(pending.fees1, 0);

        stock.setBlockedSender(address(router));
        bytes memory blocked =
            abi.encodeWithSelector(SenderRestrictedStock.SenderBlocked.selector, address(router));
        vm.startPrank(alice);
        vm.expectRevert(blocked);
        router.collectFeesTo(id, bob, block.timestamp);
        vm.expectRevert(blocked);
        router.exitPositionTo(id, bob, 0, 0, block.timestamp);
        vm.expectRevert(
            abi.encodeWithSelector(ValariRouterV3.EjectDisabled.selector, pending.poolId)
        );
        router.ejectPosition(id, alice);
        vm.stopPrank();
        assertEq(positionManager.ownerOf(id), address(router));
        assertEq(router.getPosition(id).fees0, pending.fees0);
        assertEq(router.getPosition(id).fees1, pending.fees1);

        router.setDepositsDisabled(pending.poolId, true);
        compoundRouter.setKeeper(address(0));
        router.setEjectEnabled(pending.poolId, true);
        vm.prank(alice);
        router.ejectPosition(id, alice);
        assertEq(positionManager.ownerOf(id), alice);
        assertEq(positionManager.getPositionLiquidity(id), pending.liquidity);
        ValariRouterV3.PositionView memory ejected = router.getPosition(id);
        assertTrue(ejected.closed);
        assertEq(ejected.feesCollected0, pending.feesCollected0);
        assertEq(ejected.feesCollected1, pending.feesCollected1);

        vm.prank(alice);
        vm.expectRevert(blocked);
        compoundRouter.withdrawCompoundReserve(id, address(stock), bob, stockCredit);
        vm.prank(feeRecipient);
        vm.expectRevert(blocked);
        router.withdrawCommission(address(stock), bob, stockCommission);
        (uint256 reserve0, uint256 reserve1, bool keeperEnabled) =
            compoundRouter.getCompoundReserve(id);
        assertFalse(keeperEnabled);
        assertEq(reserve0, harvested.amount0);
        assertEq(reserve1, harvested.amount1);
        assertEq(compoundRouter.totalCompoundReserve(address(stock)), stockCredit);
        assertEq(router.claimableCommission(feeRecipient, address(stock)), stockCommission);
        assertEq(router.totalClaimableCommission(address(stock)), stockCommission);
        assertEq(stock.balanceOf(address(router)), stockCredit + stockCommission);
        assertEq(stock.balanceOf(bob), 0);

        uint256 bobCash = token0.balanceOf(bob);
        vm.prank(alice);
        assertEq(
            compoundRouter.withdrawCompoundReserve(id, address(token0), bob, cashCredit), cashCredit
        );
        assertEq(token0.balanceOf(bob) - bobCash, cashCredit);
        assertEq(compoundRouter.totalCompoundReserve(address(token0)), 0);
        assertEq(compoundRouter.totalCompoundReserve(address(stock)), stockCredit);
        _assertBacking();

        // The beneficiary can redeem the NFT directly through v4 even during the sender block.
        uint256 aliceStock = stock.balanceOf(alice);
        uint256 aliceCash = token0.balanceOf(alice);
        bytes[] memory actions = new bytes[](2);
        actions[0] = abi.encode(id, uint128(0), uint128(0), bytes(""));
        actions[1] = abi.encode(stockPool.currency0, stockPool.currency1, alice);
        vm.prank(alice);
        positionManager.modifyLiquidities(
            abi.encode(
                abi.encodePacked(uint8(Actions.BURN_POSITION), uint8(Actions.TAKE_PAIR)), actions
            ),
            block.timestamp
        );
        assertEq(
            stock.balanceOf(alice) - aliceStock,
            stockIs0 ? pending.amount0 + pending.fees0 : pending.amount1 + pending.fees1
        );
        assertEq(
            token0.balanceOf(alice) - aliceCash,
            stockIs0 ? pending.amount1 + pending.fees1 : pending.amount0 + pending.fees0
        );
        assertEq(stock.balanceOf(address(router)), stockCredit + stockCommission);

        stock.setBlockedSender(address(0));
        vm.prank(alice);
        assertEq(
            compoundRouter.withdrawCompoundReserve(id, address(stock), bob, stockCredit),
            stockCredit
        );
        vm.prank(feeRecipient);
        router.withdrawCommission(address(stock), feeRecipient, stockCommission);
        assertEq(stock.balanceOf(bob), stockCredit);
        assertEq(stock.balanceOf(feeRecipient), stockCommission);
        assertEq(stock.balanceOf(address(router)), 0);
        assertEq(compoundRouter.totalCompoundReserve(address(stock)), 0);
        assertEq(router.totalClaimableCommission(address(stock)), 0);
        (reserve0, reserve1,) = compoundRouter.getCompoundReserve(id);
        assertEq(reserve0, 0);
        assertEq(reserve1, 0);
    }

    function testAtomicSlippageDeadlineAndSettlementFailuresRestoreFees() public {
        uint256 id = _openDefault(alice);
        _donate(1 ether, 2 ether);
        ValariRouterV3.PositionView memory beforePosition = router.getPosition(id);
        ValariAutoCompoundRouter.CompoundParams memory params = _params();

        vm.prank(keeper);
        vm.expectRevert(ValariRouterV3.InvalidLiquidity.selector);
        compoundRouter.addLiquidity(id, params);

        params.deadline--;
        vm.prank(keeper);
        vm.expectRevert(ValariRouterV3.DeadlineExpired.selector);
        compoundRouter.compoundFees(id, params);
        params.deadline = block.timestamp;

        params.minLiquidity = type(uint128).max;
        vm.prank(keeper);
        vm.expectPartialRevert(ValariRouterV3.LiquidityBelowMinimum.selector);
        compoundRouter.compoundFees(id, params);
        params.minLiquidity = 1;

        params.sqrtPriceMinX96--;
        params.sqrtPriceMaxX96--;
        vm.prank(keeper);
        vm.expectPartialRevert(ValariRouterV3.PriceOutOfBounds.selector);
        compoundRouter.compoundFees(id, params);
        params = _params();

        token0.setBlockedRecipient(address(manager), true);
        vm.prank(keeper);
        vm.expectRevert();
        compoundRouter.compoundFees(id, params);
        token0.setBlockedRecipient(address(manager), false);

        (uint256 reserve0, uint256 reserve1,) = compoundRouter.getCompoundReserve(id);
        assertEq(reserve0, 0);
        assertEq(reserve1, 0);
        assertEq(router.totalClaimableCommission(address(token0)), 0);
        assertEq(router.totalClaimableCommission(address(token1)), 0);
        assertEq(router.getPosition(id).fees0, beforePosition.fees0);
        assertEq(router.getPosition(id).fees1, beforePosition.fees1);
        assertEq(router.getPosition(id).liquidity, beforePosition.liquidity);
        _assertNoAllowances();

        vm.prank(alice);
        assertGt(compoundRouter.compoundFees(id, params), 0);
        assertEq(router.totalClaimableCommission(address(token0)), beforePosition.fees0 / 10);
        assertEq(router.totalClaimableCommission(address(token1)), beforePosition.fees1 / 10);
        _assertBacking();
        _assertNoAllowances();
    }

    function testCommissionAndReserveWithdrawalsProtectOtherLiabilitiesDuringShortfall() public {
        uint256 aliceId = _openDefault(alice);
        uint256 bobId = _openDefault(bob);
        _donate(1 ether, 2 ether);
        vm.prank(keeper);
        ValariRouterV3.Payout memory aliceFees =
            compoundRouter.collectCompoundFees(aliceId, block.timestamp);
        vm.prank(keeper);
        ValariRouterV3.Payout memory bobFees =
            compoundRouter.collectCompoundFees(bobId, block.timestamp);
        uint256 commission = aliceFees.commission0 + bobFees.commission0;
        uint256 reserves = aliceFees.amount0 + bobFees.amount0;
        address token = address(token0);

        deal(token, address(router), reserves);
        vm.prank(feeRecipient);
        vm.expectRevert(ValariRouterV3.InsufficientProceeds.selector);
        router.withdrawCommission(token, feeRecipient, 1);
        vm.prank(alice);
        vm.expectRevert(ValariRouterV3.InsufficientProceeds.selector);
        compoundRouter.withdrawCompoundReserve(aliceId, token, alice, aliceFees.amount0);

        uint256 safelyAvailable = aliceFees.amount0 - commission;
        vm.prank(alice);
        compoundRouter.withdrawCompoundReserve(aliceId, token, alice, safelyAvailable);
        assertEq(token0.balanceOf(address(router)), bobFees.amount0 + commission);
        (uint256 alice0,,) = compoundRouter.getCompoundReserve(aliceId);
        (uint256 bob0,,) = compoundRouter.getCompoundReserve(bobId);
        assertEq(alice0, commission);
        assertEq(bob0, bobFees.amount0);
        assertEq(router.totalClaimableCommission(token), commission);

        token0.mint(address(router), commission);
        vm.prank(feeRecipient);
        router.withdrawCommission(token, feeRecipient, commission);
        assertEq(token0.balanceOf(address(router)), compoundRouter.totalCompoundReserve(token));
        _assertBacking();
    }

    function testHarvesterAccountsForActualReceiptsFromTaxedToken() public {
        uint256 id = _openDefault(alice);
        _donate(1 ether, 2 ether);
        ValariRouterV3.PositionView memory pending = router.getPosition(id);
        token0.setTransferFee(125);
        vm.prank(alice);
        ValariRouterV3.Payout memory payout =
            compoundRouter.collectCompoundFees(id, block.timestamp);
        uint256 actual0 = pending.fees0 - pending.fees0 * 125 / 10_000;
        assertEq(payout.fees0, actual0);
        assertEq(payout.fees1, pending.fees1);
        assertEq(payout.commission0, actual0 / 10);
        assertEq(payout.commission1, pending.fees1 / 10);
        (uint256 reserve0, uint256 reserve1,) = compoundRouter.getCompoundReserve(id);
        assertEq(reserve0, actual0 - payout.commission0);
        assertEq(reserve1, payout.fees1 - payout.commission1);
        _assertBacking();
    }

    function testTaxedReserveWithdrawalDebitsSenderSpendAndRecipientReceivesLess() public {
        uint256 id = _openDefault(alice);
        _donate(1 ether, 2 ether);
        vm.prank(keeper);
        ValariRouterV3.Payout memory harvested =
            compoundRouter.collectCompoundFees(id, block.timestamp);
        uint256 requested = harvested.amount0 / 2;
        uint256 taxBps = 125;
        token0.setTransferFee(taxBps);
        uint256 routerBefore = token0.balanceOf(address(router));
        uint256 bobBefore = token0.balanceOf(bob);
        uint256 supplyBefore = token0.totalSupply();
        vm.expectEmit(true, true, true, true, address(router));
        emit ValariAutoCompoundRouter.CompoundReserveWithdrawn(id, address(token0), bob, requested);
        vm.prank(alice);
        uint256 spent = compoundRouter.withdrawCompoundReserve(id, address(token0), bob, requested);
        assertEq(spent, requested);
        assertEq(routerBefore - token0.balanceOf(address(router)), spent);
        uint256 tax = spent * taxBps / 10_000;
        assertGt(tax, 0);
        assertEq(token0.balanceOf(bob) - bobBefore, spent - tax);
        assertEq(supplyBefore - token0.totalSupply(), tax);
        (uint256 reserve0, uint256 reserve1,) = compoundRouter.getCompoundReserve(id);
        assertEq(reserve0, harvested.amount0 - spent);
        assertEq(reserve1, harvested.amount1);
        assertEq(router.totalClaimableCommission(address(token0)), harvested.commission0);
        _assertBacking();
    }

    function testTaxedPermit2SettlementRevertsAndReserveCanBeReinvestedAfterTaxClears() public {
        uint256 id = _openDefault(alice);
        _donate(1 ether, 2 ether);
        vm.prank(keeper);
        ValariRouterV3.Payout memory harvested =
            compoundRouter.collectCompoundFees(id, block.timestamp);
        uint128 beforeLiquidity = positionManager.getPositionLiquidity(id);
        uint256 poolBefore = token0.balanceOf(address(manager));
        uint256 supplyBefore = token0.totalSupply();
        ValariAutoCompoundRouter.CompoundParams memory params = _params();
        token0.setTransferFee(125);
        vm.prank(keeper);
        vm.expectRevert(IPoolManager.CurrencyNotSettled.selector);
        compoundRouter.addLiquidity(id, params);
        (uint256 reserve0, uint256 reserve1,) = compoundRouter.getCompoundReserve(id);
        assertEq(reserve0, harvested.amount0);
        assertEq(reserve1, harvested.amount1);
        assertEq(token0.balanceOf(address(manager)), poolBefore);
        assertEq(token0.totalSupply(), supplyBefore);
        assertEq(positionManager.getPositionLiquidity(id), beforeLiquidity);
        _assertBacking();
        _assertNoAllowances();

        token0.setTransferFee(0);
        vm.prank(keeper);
        uint128 added = compoundRouter.addLiquidity(id, params);
        assertGt(added, 0);
        assertEq(positionManager.getPositionLiquidity(id), beforeLiquidity + added);
        (reserve0,,) = compoundRouter.getCompoundReserve(id);
        assertEq(token0.balanceOf(address(manager)) - poolBefore, harvested.amount0 - reserve0);
        _assertBacking();
        _assertNoAllowances();
    }

    function testReserveWithdrawalDebitsActualSpendAndRejectsNoOp() public {
        StickySenderToken stock = new StickySenderToken();
        stock.mint(alice, BUDGET);
        (uint256 id, PoolKey memory stockPool) = _openStock(address(stock));
        PoolDonor donor = new PoolDonor(manager);
        token0.mint(address(donor), 1 ether);
        stock.mint(address(donor), 1 ether);
        donor.donate(stockPool, 1 ether, 1 ether);
        vm.prank(keeper);
        compoundRouter.collectCompoundFees(id, block.timestamp);

        (uint256 reserve0, uint256 reserve1,) = compoundRouter.getCompoundReserve(id);
        uint256 credit =
            Currency.unwrap(stockPool.currency0) == address(stock) ? reserve0 : reserve1;
        stock.setStickySender(address(router));
        vm.prank(alice);
        uint256 spent = compoundRouter.withdrawCompoundReserve(id, address(stock), bob, credit);
        assertEq(spent, credit - 1);
        assertEq(stock.balanceOf(bob), spent);
        assertEq(compoundRouter.totalCompoundReserve(address(stock)), 1);

        vm.prank(alice);
        vm.expectPartialRevert(ValariRouterV3.UnsupportedToken.selector);
        compoundRouter.withdrawCompoundReserve(id, address(stock), bob, 1);
        stock.setStickySender(address(0));
        vm.prank(alice);
        compoundRouter.withdrawCompoundReserve(id, address(stock), bob, 1);
        assertEq(stock.balanceOf(bob), credit);
        assertEq(compoundRouter.totalCompoundReserve(address(stock)), 0);
        assertEq(stock.balanceOf(address(router)), router.totalClaimableCommission(address(stock)));
    }

    function testApprovalCallbackCannotUseFreshFeesToOffsetSettlement() public {
        ApproveHookToken stock = new ApproveHookToken();
        stock.mint(alice, BUDGET);
        (uint256 id, PoolKey memory stockPool) = _openStock(address(stock));
        PoolDonor donor = new PoolDonor(manager);
        token0.mint(address(donor), 2 ether);
        stock.mint(address(donor), 2 ether);
        donor.donate(stockPool, 1 ether, 1 ether);
        vm.prank(keeper);
        compoundRouter.collectCompoundFees(id, block.timestamp);
        (uint256 reserve0, uint256 reserve1,) = compoundRouter.getCompoundReserve(id);
        uint128 liquidity = positionManager.getPositionLiquidity(id);
        stock.setHook(
            address(router),
            address(donor),
            abi.encodeCall(PoolDonor.donate, (stockPool, 0.1 ether, 0.1 ether))
        );

        vm.prank(keeper);
        vm.expectRevert(ValariRouterV3.UnexpectedPosition.selector);
        compoundRouter.addLiquidity(id, _params());
        assertFalse(stock.fired());
        assertEq(positionManager.getPositionLiquidity(id), liquidity);
        (uint256 after0, uint256 after1,) = compoundRouter.getCompoundReserve(id);
        assertEq(after0, reserve0);
        assertEq(after1, reserve1);
    }

    function _openStock(address stock) internal returns (uint256 id, PoolKey memory stockPool) {
        (address low, address high) =
            stock < address(token0) ? (stock, address(token0)) : (address(token0), stock);
        stockPool = PoolKey({
            currency0: Currency.wrap(low),
            currency1: Currency.wrap(high),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(0))
        });
        manager.initialize(stockPool, SQRT_ONE);
        bytes32 stockPoolId = router.addPool(stockPool);
        assertTrue(router.depositsDisabled(stockPoolId));
        router.setDepositsDisabled(stockPoolId, false);
        vm.startPrank(alice);
        IERC20(stock).approve(address(router), type(uint256).max);
        (id,,,) = compoundRouter.openPositionWithAutoCompound(
            stockPoolId, BUDGET, BUDGET, -600, 600, 1, SQRT_ONE, SQRT_ONE, block.timestamp
        );
        vm.stopPrank();
    }
}
