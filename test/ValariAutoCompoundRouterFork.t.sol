// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {ValariKeeperGuard} from "../src/ValariKeeperGuard.sol";
import {ValariAutoCompoundRouter} from "../src/ValariAutoCompoundRouter.sol";
import {ValariRouterV3} from "../src/ValariRouterV3.sol";
import {ValariRouterV3ForkBase} from "./ValariRouterV3Fork.t.sol";

/// @notice Exercises same-NFT compounding on a local fork with real Robinhood tokens.
contract ValariAutoCompoundRouterForkTest is ValariRouterV3ForkBase {
    address private keeper = makeAddr("compound fork keeper");

    function testForkCompoundsGoogleStockAsCurrency0() public onlyFork {
        PoolKey memory key = router.getPoolKey(GOOGL_POOL);
        assertEq(Currency.unwrap(key.currency0), GOOGL);
        assertEq(Currency.unwrap(key.currency1), USDG);
        _checkCompoundLifecycle(GOOGL_POOL, 10 ether, 10_000e6);
    }

    function testForkCompoundsNvidiaStockAsCurrency1() public onlyFork {
        PoolKey memory key = router.getPoolKey(NVDA_POOL);
        assertEq(Currency.unwrap(key.currency0), USDG);
        assertEq(Currency.unwrap(key.currency1), NVDA);
        _checkCompoundLifecycle(NVDA_POOL, 10_000e6, 10 ether);
    }

    function testForkExistingV3ManualAndAutomaticPositionsCoexist() public onlyFork {
        // Use the deployed previous router only inside the isolated fork.
        ValariRouterV3 previous = ValariRouterV3(0x4Fe8ccbc4Ac98D68b69DbF9c2fbc13F8BdCA915d);
        router = previous;
        PoolKey[] memory pools = new PoolKey[](1);
        pools[0] = previous.getPoolKey(NVDA_POOL);
        int24 center = _centerTick(NVDA_POOL, pools[0].tickSpacing);
        uint256 oldId = _openFor(user, NVDA_POOL, 10_000e6, 10 ether, center - 1200, center + 1200);
        uint256 oldCount = previous.depositCount(user);
        ValariAutoCompoundRouter current = _deployCompoundRouter(pools);
        current.setDepositsDisabled(NVDA_POOL, false);
        uint256 manual = _openFor(user, NVDA_POOL, 10_000e6, 10 ether, center - 1200, center + 1200);
        uint256 automatic = _openInRange(user, NVDA_POOL, pools[0].tickSpacing, 10_000e6, 10 ether);
        assertEq(current.depositCount(user), 2);
        assertEq(previous.depositCount(user), oldCount);
        assertEq(previous.getPosition(oldId).nftOwner, address(previous));
        assertEq(current.getPosition(manual).nftOwner, address(current));
        assertFalse(current.positionKeeperOptedIn(manual));
        assertTrue(current.positionKeeperOptedIn(automatic));
        _donate(pools[0], 10_000e6, 10 ether);
        vm.startPrank(keeper);
        vm.expectRevert(abi.encodeWithSelector(ValariRouterV3.UnknownPosition.selector, oldId));
        current.collectCompoundFees(oldId, block.timestamp);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        current.collectCompoundFees(manual, block.timestamp);
        vm.stopPrank();
        uint160 price = current.getPosition(automatic).sqrtPriceX96;
        vm.prank(keeper);
        assertGt(current.compoundFees(automatic, _params(10_000e6, 10 ether, price)), 0);
        vm.startPrank(user);
        assertGt(previous.collectFees(oldId, block.timestamp).amount0, 0);
        assertGt(current.collectFees(manual, block.timestamp).amount0, 0);
        previous.exitPosition(oldId, 0, 0, block.timestamp);
        current.exitPosition(manual, 0, 0, block.timestamp);
        current.exitPosition(automatic, 0, 0, block.timestamp);
        vm.stopPrank();
        assertTrue(previous.getPosition(oldId).closed);
        assertTrue(current.getPosition(manual).closed);
        assertTrue(current.getPosition(automatic).closed);
    }

    function testForkGuardEnforcesPriceAndDepositorChoice() public onlyFork {
        PoolKey[] memory pools = new PoolKey[](1);
        pools[0] = router.getPoolKey(NVDA_POOL);
        ValariAutoCompoundRouter current = _deployCompoundRouter(pools);
        (address attestor, uint256 fixtureKey) = makeAddrAndKey("fork fixture price signer");
        ValariKeeperGuard guard = new ValariKeeperGuard(current, keeper, attestor);
        current.setKeeper(address(guard));
        current.setDepositsDisabled(NVDA_POOL, false);
        uint256 id = _openInRange(user, NVDA_POOL, pools[0].tickSpacing, 10_000e6, 10 ether);
        _donate(pools[0], 10_000e6, 10 ether);
        ValariRouterV3.PositionView memory beforePosition = current.getPosition(id);
        uint160 price = beforePosition.sqrtPriceX96;
        uint64 at = uint64(block.timestamp);
        // Synthetic attestations exercise on-chain validation only. The worker must
        // obtain independent real prices before it can be used outside this fork.
        bytes memory bad = _signPrice(guard, fixtureKey, price / 2, at);
        bytes memory good = _signPrice(guard, fixtureKey, price, at);
        vm.prank(keeper);
        vm.expectPartialRevert(ValariRouterV3.PriceOutOfBounds.selector);
        guard.compound(id, price / 2, at, bad, 10_000e6, 10 ether, 1);
        assertEq(guard.lastRun(id), 0);
        assertEq(current.getPosition(id).fees0, beforePosition.fees0);

        vm.prank(user);
        current.setPositionKeeperEnabled(id, false);
        vm.prank(keeper);
        vm.expectRevert(ValariRouterV3.NotPositionOwner.selector);
        guard.compound(id, price, at, good, 10_000e6, 10 ether, 1);
        assertEq(guard.lastRun(id), 0);

        vm.prank(user);
        current.setPositionKeeperEnabled(id, true);
        vm.prank(keeper);
        uint128 added = guard.compound(id, price, at, good, 10_000e6, 10 ether, 1);
        assertGt(added, 0);
        assertEq(current.getPosition(id).liquidity, beforePosition.liquidity + added);
        assertEq(guard.lastRun(id), block.timestamp);
        vm.prank(keeper);
        vm.expectRevert(ValariKeeperGuard.Cooldown.selector);
        guard.compound(id, price, at, good, 10_000e6, 10 ether, 1);
    }

    function _signPrice(ValariKeeperGuard guard, uint256 fixtureKey, uint160 price, uint64 at)
        private
        view
        returns (bytes memory)
    {
        bytes32 hash = keccak256(
            abi.encode(block.chainid, address(guard), address(router), NVDA_POOL, price, at)
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(fixtureKey, MessageHashUtils.toEthSignedMessageHash(hash));
        return abi.encodePacked(r, s, v);
    }

    function testForkReservesStaySeparateAcrossPoolsSharingCashToken() public onlyFork {
        PoolKey[] memory pools = new PoolKey[](2);
        pools[0] = router.getPoolKey(GOOGL_POOL);
        pools[1] = router.getPoolKey(NVDA_POOL);
        ValariAutoCompoundRouter compoundRouter = _deployCompoundRouter(pools);
        router.setDepositsDisabled(GOOGL_POOL, false);
        router.setDepositsDisabled(NVDA_POOL, false);
        uint256 googleId = _openInRange(user, GOOGL_POOL, pools[0].tickSpacing, 10 ether, 10_000e6);
        uint256 nvidiaId =
            _openInRange(outsider, NVDA_POOL, pools[1].tickSpacing, 10_000e6, 10 ether);
        _donate(pools[0], 10 ether, 10_000e6);
        _donate(pools[1], 10_000e6, 10 ether);

        vm.prank(keeper);
        compoundRouter.collectCompoundFees(nvidiaId, block.timestamp);
        (uint256 nvidiaCash, uint256 nvidiaStock,) = compoundRouter.getCompoundReserve(nvidiaId);
        assertGt(nvidiaCash, 0);
        assertGt(nvidiaStock, 0);

        uint160 price = router.getPosition(googleId).sqrtPriceX96;
        vm.prank(keeper);
        uint128 added = compoundRouter.compoundFees(googleId, _params(10 ether, 10_000e6, price));
        assertGt(added, 0);
        (uint256 afterCash, uint256 afterStock,) = compoundRouter.getCompoundReserve(nvidiaId);
        assertEq(afterCash, nvidiaCash);
        assertEq(afterStock, nvidiaStock);

        (, uint256 googleCash,) = compoundRouter.getCompoundReserve(googleId);
        assertEq(compoundRouter.totalCompoundReserve(USDG), googleCash + nvidiaCash);
        uint256 holderCash = IERC20(USDG).balanceOf(outsider);
        vm.prank(outsider);
        assertEq(
            compoundRouter.withdrawCompoundReserve(nvidiaId, USDG, outsider, nvidiaCash), nvidiaCash
        );
        assertEq(IERC20(USDG).balanceOf(outsider) - holderCash, nvidiaCash);
        assertEq(compoundRouter.totalCompoundReserve(USDG), googleCash);
    }

    function _deployCompoundRouter(PoolKey[] memory pools)
        private
        returns (ValariAutoCompoundRouter compoundRouter)
    {
        compoundRouter = new ValariAutoCompoundRouter(
            positionManager, stateView, USDG, pools, address(0)
        );
        router = compoundRouter;
        assertEq(compoundRouter.keeper(), address(0));

        // Exercise funded states only on this isolated local fork.
        compoundRouter.setKeeper(keeper);
        router.setFeeRecipient(treasury);
    }

    function _checkCompoundLifecycle(bytes32 poolId, uint128 budget0, uint128 budget1) private {
        PoolKey memory key = router.getPoolKey(poolId);
        PoolKey[] memory pools = new PoolKey[](1);
        pools[0] = key;
        ValariAutoCompoundRouter compoundRouter = _deployCompoundRouter(pools);
        assertTrue(router.depositsDisabled(poolId));
        router.setDepositsDisabled(poolId, false);
        uint256 tokenId = _openInRange(user, poolId, key.tickSpacing, budget0, budget1);
        _donate(key, budget0, budget1);

        ValariRouterV3.PositionView memory beforePosition = router.getPosition(tokenId);
        assertGt(beforePosition.fees0, 0);
        assertGt(beforePosition.fees1, 0);
        uint256 nextTokenId = positionManager.nextTokenId();
        vm.prank(keeper);
        uint128 addedLiquidity = compoundRouter.compoundFees(
            tokenId, _params(budget0, budget1, beforePosition.sqrtPriceX96)
        );
        ValariRouterV3.PositionView memory afterPosition = router.getPosition(tokenId);
        assertGt(addedLiquidity, 0);
        assertEq(afterPosition.liquidity, beforePosition.liquidity + addedLiquidity);
        assertEq(afterPosition.nftOwner, address(router));
        assertEq(afterPosition.tickLower, beforePosition.tickLower);
        assertEq(afterPosition.tickUpper, beforePosition.tickUpper);
        assertEq(positionManager.nextTokenId(), nextTokenId);
        assertEq(afterPosition.fees0, 0);
        assertEq(afterPosition.fees1, 0);
        assertApproxEqAbs(
            afterPosition.feesCollected0, beforePosition.fees0, router.MAX_PAYOUT_DUST()
        );
        assertApproxEqAbs(
            afterPosition.feesCollected1, beforePosition.fees1, router.MAX_PAYOUT_DUST()
        );
        assertEq(afterPosition.commissionAccrued0, afterPosition.feesCollected0 / 10);
        assertEq(afterPosition.commissionAccrued1, afterPosition.feesCollected1 / 10);

        _checkHarvestAndExitAfterPause(compoundRouter, key, tokenId, afterPosition);
    }

    function _openInRange(
        address beneficiary,
        bytes32 poolId,
        int24 spacing,
        uint128 budget0,
        uint128 budget1
    ) private returns (uint256) {
        int24 center = _centerTick(poolId, spacing);
        PoolKey memory key = router.getPoolKey(poolId);
        address token0 = Currency.unwrap(key.currency0);
        address token1 = Currency.unwrap(key.currency1);
        deal(token0, beneficiary, budget0);
        deal(token1, beneficiary, budget1);
        ValariRouterV3.DepositQuote memory quote =
            router.previewDeposit(poolId, budget0, budget1, center - 1200, center + 1200);
        ValariAutoCompoundRouter compoundRouter = ValariAutoCompoundRouter(address(router));
        vm.startPrank(beneficiary);
        IERC20(token0).approve(address(router), budget0);
        IERC20(token1).approve(address(router), budget1);
        (uint256 id,,,) = compoundRouter.openPositionWithAutoCompound(
            poolId,
            budget0,
            budget1,
            center - 1200,
            center + 1200,
            quote.liquidity,
            quote.sqrtPriceX96,
            quote.sqrtPriceX96,
            block.timestamp + 300
        );
        vm.stopPrank();
        assertTrue(compoundRouter.positionKeeperOptedIn(id));
        assertEq(router.getPosition(id).nftOwner, address(router));
        return id;
    }

    function _params(uint128 budget0, uint128 budget1, uint160 price)
        private
        view
        returns (ValariAutoCompoundRouter.CompoundParams memory)
    {
        return ValariAutoCompoundRouter.CompoundParams({
            amount0Max: budget0,
            amount1Max: budget1,
            minLiquidity: 1,
            sqrtPriceMinX96: price,
            sqrtPriceMaxX96: price,
            deadline: block.timestamp
        });
    }

    function _checkHarvestAndExitAfterPause(
        ValariAutoCompoundRouter compoundRouter,
        PoolKey memory key,
        uint256 tokenId,
        ValariRouterV3.PositionView memory compoundPosition
    ) private {
        router.setDepositsDisabled(compoundPosition.poolId, true);
        _donate(key, compoundPosition.amount0, compoundPosition.amount1);
        (uint256 beforeReserve0, uint256 beforeReserve1,) =
            compoundRouter.getCompoundReserve(tokenId);
        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(
                ValariRouterV3.DepositsDisabled.selector, compoundPosition.poolId
            )
        );
        compoundRouter.collectCompoundFees(tokenId, block.timestamp);
        vm.prank(user);
        ValariRouterV3.Payout memory harvested =
            compoundRouter.collectCompoundFees(tokenId, block.timestamp);
        assertGt(harvested.amount0, 0);
        assertGt(harvested.amount1, 0);
        (uint256 reserve0, uint256 reserve1,) = compoundRouter.getCompoundReserve(tokenId);
        assertEq(reserve0, beforeReserve0 + harvested.amount0);
        assertEq(reserve1, beforeReserve1 + harvested.amount1);

        vm.prank(user);
        ValariRouterV3.Payout memory payout = router.exitPosition(
            tokenId,
            uint128(compoundPosition.amount0),
            uint128(compoundPosition.amount1),
            block.timestamp
        );
        assertApproxEqAbs(payout.principal0, compoundPosition.amount0, router.MAX_PAYOUT_DUST());
        assertApproxEqAbs(payout.principal1, compoundPosition.amount1, router.MAX_PAYOUT_DUST());
        assertEq(payout.fees0, 0);
        assertEq(payout.fees1, 0);
        assertTrue(router.getPosition(tokenId).closed);

        _checkReserveAndCommission(
            Currency.unwrap(key.currency0),
            reserve0,
            (compoundPosition.feesCollected0 + harvested.fees0) / 10
        );
        _checkReserveAndCommission(
            Currency.unwrap(key.currency1),
            reserve1,
            (compoundPosition.feesCollected1 + harvested.fees1) / 10
        );
    }

    function _checkReserveAndCommission(address token, uint256 reserve, uint256 commission)
        private
    {
        assertGt(commission, 0);
        assertEq(router.claimableCommission(treasury, token), commission);
        IERC20 currency = IERC20(token);
        assertGe(currency.balanceOf(address(router)), reserve + commission);
        uint256 beforeTreasury = currency.balanceOf(treasury);
        vm.prank(treasury);
        router.withdrawCommission(token, treasury, commission);
        uint256 received = currency.balanceOf(treasury) - beforeTreasury;
        assertGt(received, 0);
        assertApproxEqAbs(received, commission, router.MAX_PAYOUT_DUST());
        assertEq(router.claimableCommission(treasury, token), 0);
        assertGe(currency.balanceOf(address(router)), reserve);
    }
}
