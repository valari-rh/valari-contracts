// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {ValariRouterV3Fixture} from "./ValariRouterV3.t.sol";
import {ValariRouterV3 as V3} from "../src/ValariRouterV3.sol";
import {ValariStrategyFactory as Factory} from "../src/ValariStrategyFactory.sol";
import {ValariPositionAccount as SmartAccount} from "../src/ValariPositionAccount.sol";
import {ValariAutoCompoundRouter} from "../src/ValariAutoCompoundRouter.sol";
import {ValariKeeperGuard} from "../src/ValariKeeperGuard.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

contract ValariStrategyFactoryTest is ValariRouterV3Fixture {
    Factory factory;
    ValariKeeperGuard guard;
    address operator = makeAddr("gas wallet");
    uint256 constant TEST_KEY = 123456;

    function _deployRouter(PoolKey[] memory pools) internal override returns (V3) {
        ValariAutoCompoundRouter current = new ValariAutoCompoundRouter(
            positionManager, stateView, address(token0), pools, address(0)
        );
        current.setDepositsDisabled(poolId, false);
        guard = new ValariKeeperGuard(current, operator, vm.addr(TEST_KEY));
        current.setKeeper(address(guard));
        factory = new Factory(guard);
        return current;
    }

    function _new(int24 lower, int24 upper, bool compound) private returns (uint256 id) {
        uint128 a = upper < 0 ? 0 : 10 ether;
        uint128 b = lower > 0 ? 0 : 10 ether;
        vm.startPrank(alice);
        token0.approve(address(factory), a);
        token1.approve(address(factory), b);
        (id,,,) = factory.openStrategy(
            poolId,
            a,
            b,
            lower,
            upper,
            1,
            SQRT_ONE,
            SQRT_ONE,
            block.timestamp,
            compound,
            1000,
            50,
            uint64(block.timestamp + 90 days)
        );
        vm.stopPrank();
    }

    function _sample(uint160 price, uint64 at) private view returns (Factory.Sample memory) {
        bytes32 hash = keccak256(
            abi.encode(block.chainid, address(guard), address(router), poolId, price, at)
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(TEST_KEY, MessageHashUtils.toEthSignedMessageHash(hash));
        return Factory.Sample(price, at, abi.encodePacked(r, s, v));
    }

    function _proof() private returns (Factory.Sample[] memory proof) {
        (uint160 price,,,) = stateView.getSlot0(PoolId.wrap(poolId));
        proof = new Factory.Sample[](7);
        uint64 start = uint64(block.timestamp);
        for (uint64 i; i < 7; ++i) {
            proof[i] = _sample(price, start + i * 300);
        }
        vm.warp(start + 1800);
    }

    function _reject(uint256 id, Factory.Sample[] memory proof, bytes4 errorSelector) private {
        vm.expectRevert(errorSelector);
        vm.prank(operator);
        factory.runAutomation(id, true, proof);
    }

    function testMoveBelowAndRecenter() public {
        _move(true, false);
    }

    function testMoveAboveAndRecenterWithFees() public {
        _move(false, true);
    }

    function _move(bool below, bool compound) private {
        (uint256 original,,,) = _open(bob, 500_000 ether, 500_000 ether, -2400, 2400);
        uint256 id = _new(-120, 120, compound);
        address account = factory.getPosition(id).nftOwner;
        token0.mint(account, 42);
        token1.mint(account, 37);
        manager.unlock(abi.encode(true, false, 1 ether, 1 ether));
        manager.unlock(abi.encode(false, below, 100_000 ether, uint256(0)));
        V3.PositionView memory prior = factory.getPosition(id);
        assertFalse(prior.inRange);
        uint256 balance0 = token0.balanceOf(alice);
        uint256 balance1 = token1.balanceOf(alice);
        Factory.Sample[] memory proof = _proof();
        vm.prank(operator);
        uint256 next = factory.runAutomation(id, true, proof);
        V3.PositionView memory active = factory.getPosition(next);
        assertTrue(factory.getPosition(id).closed);
        assertTrue(active.inRange);
        assertGt(active.liquidity, 0);
        assertEq(active.owner, alice);
        assertEq(active.nftOwner, account);
        assertEq(positionManager.ownerOf(original), address(router));
        assertEq(factory.accountCount(), 1);
        assertEq(factory.currentIdAt(0), next);
        assertEq(factory.depositCount(alice), 2);
        (V3.PositionView[] memory rows, uint256 cursor) = factory.getUserPositions(alice, 0, 10);
        assertEq(cursor, 2);
        assertEq(rows.length, 1);
        assertEq(rows[0].tokenId, next);
        (, uint256 successor,,,,,, uint64 last,,) = factory.getStrategy(id);
        assertEq(successor, next);
        assertEq(last, block.timestamp);
        assertEq(token0.balanceOf(feeRecipient), prior.commission0);
        assertEq(token1.balanceOf(feeRecipient), prior.commission1);
        if (!compound) {
            assertGe(token0.balanceOf(alice), balance0 + prior.netFees0);
            assertGe(token1.balanceOf(alice), balance1 + prior.netFees1);
        }
        assertEq(token0.balanceOf(account), 42);
        assertEq(token1.balanceOf(account), 37);
        assertEq(token0.balanceOf(address(factory)), 0);
        assertEq(token1.balanceOf(address(factory)), 0);
        assertEq(token0.allowance(account, address(permit2)), 0);
        assertEq(token1.allowance(account, address(permit2)), 0);
        (uint160 amount0,,) = permit2.allowance(account, address(token0), address(positionManager));
        (uint160 amount1,,) = permit2.allowance(account, address(token1), address(positionManager));
        assertEq(amount0, 0);
        assertEq(amount1, 0);
        _reject(id, proof, Factory.Inactive.selector);
        vm.prank(alice);
        factory.setAutomation(next, true, false, 1200, 25, uint64(block.timestamp + 1 days));
        _reject(next, proof, Factory.Inactive.selector);
        vm.prank(alice);
        factory.exitPosition(next, 0, 0, block.timestamp);
        assertEq(factory.currentIdAt(0), 0);
        assertEq(token0.balanceOf(account), 42);
    }

    function testNoLiquidityRollIsAtomic() public {
        uint256 id = _new(300, 900, false);
        V3.PositionView memory p = factory.getPosition(id);
        Factory.Sample[] memory proof = _proof();
        vm.expectRevert();
        vm.prank(operator);
        factory.runAutomation(id, true, proof);
        assertEq(factory.currentIdAt(0), id);
        assertEq(positionManager.ownerOf(id), p.nftOwner);
        assertEq(positionManager.getPositionLiquidity(id), p.liquidity);
        assertEq(factory.depositCount(alice), 1);
    }

    function testOnlyOwnerCanRevokeAndEscapeWhilePaused() public {
        uint256 id = _new(300, 900, true);
        SmartAccount acct = SmartAccount(factory.getPosition(id).nftOwner);
        assertEq(acct.owner(), alice);
        assertEq(acct.module(), address(factory));
        vm.startPrank(operator);
        vm.expectRevert(SmartAccount.Unauthorized.selector);
        acct.release();
        vm.expectRevert(Factory.Unauthorized.selector);
        factory.exitPosition(id, 0, 0, block.timestamp);
        vm.expectRevert(Factory.Unauthorized.selector);
        factory.setAutomation(id, false, false, 0, 0, 0);
        vm.expectRevert(SmartAccount.Unauthorized.selector);
        acct.unlockCallback("");
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert(Factory.Unauthorized.selector);
        factory.ejectPosition(id, bob);
        ValariAutoCompoundRouter(address(router)).setDepositsDisabled(poolId, true);
        (,,,,,, uint64 expiry,,,) = factory.getStrategy(id);
        vm.startPrank(alice);
        factory.setAutomation(id, false, true, 1000, 50, expiry);
        factory.setAutomation(id, false, false, 0, 0, 0);
        acct.release();
        vm.stopPrank();
        assertEq(positionManager.ownerOf(id), alice);
        assertEq(factory.currentIdAt(0), 0);
        assertTrue(factory.getPosition(id).closed);
    }

    function testFeesOptInIndependentAndCooldown() public {
        uint256 id = _new(-600, 600, false);
        manager.unlock(abi.encode(true, false, 1 ether, 1 ether));
        V3.PositionView memory p = factory.getPosition(id);
        Factory.Sample[] memory proof = new Factory.Sample[](1);
        proof[0] = _sample(SQRT_ONE, uint64(block.timestamp));
        vm.expectRevert(Factory.Inactive.selector);
        vm.prank(operator);
        factory.runAutomation(id, false, proof);
        vm.prank(alice);
        factory.setAutomation(id, false, true, 1000, 50, uint64(block.timestamp + 1 days));
        vm.prank(operator);
        uint256 added = factory.runAutomation(id, false, proof);
        assertGt(added, 0);
        assertEq(factory.getPosition(id).liquidity, p.liquidity + added);
        assertEq(token0.balanceOf(feeRecipient), p.commission0);
        vm.expectRevert(Factory.Inactive.selector);
        vm.prank(operator);
        factory.runAutomation(id, false, proof);
        _reject(id, proof, Factory.Inactive.selector);
        manager.unlock(abi.encode(true, false, 2 ether, 0));
        vm.prank(alice);
        V3.Payout memory pay = factory.collectFees(id, block.timestamp);
        assertGt(pay.amount0, 0);
        assertEq(token0.balanceOf(feeRecipient), p.commission0 + pay.commission0);
    }

    function testProofAuthenticityDurationDirectionAndFreshness() public {
        uint256 id = _new(300, 900, false);
        Factory.Sample[] memory proof = _proof();
        vm.expectRevert(Factory.Unauthorized.selector);
        vm.prank(bob);
        factory.runAutomation(id, true, proof);
        uint64 start = proof[0].observed;
        proof[0] = _sample(SQRT_ONE, start + 1);
        _reject(id, proof, Factory.InvalidProof.selector);
        proof[0] = _sample(SQRT_ONE, start);
        proof[1] = _sample(SQRT_ONE, start + 421);
        _reject(id, proof, Factory.InvalidProof.selector);
        proof[1] = _sample(SQRT_ONE * 11 / 10, start + 300);
        _reject(id, proof, Factory.InvalidProof.selector);
        proof[1] = _sample(SQRT_ONE, start + 300);
        proof[1].price -= 1;
        _reject(id, proof, Factory.InvalidProof.selector);
        proof[1] = _sample(SQRT_ONE, start + 300);
        proof[6] = _sample(SQRT_ONE * 9 / 10, start + 1800);
        _reject(id, proof, Factory.PriceMismatch.selector);
        proof[6] = _sample(SQRT_ONE, start + 1800);
        vm.warp(block.timestamp + 301);
        _reject(id, proof, Factory.InvalidProof.selector);
    }

    function testRangeBufferExpiryAndPolicyLimits() public {
        uint256 id = _new(60, 600, false);
        Factory.Sample[] memory proof = _proof();
        _reject(id, proof, Factory.InvalidProof.selector);
        uint64 until = uint64(block.timestamp + 1 hours);
        vm.startPrank(alice);
        vm.expectRevert(Factory.InvalidPolicy.selector);
        factory.setAutomation(id, true, false, 499, 50, until);
        vm.expectRevert(Factory.InvalidPolicy.selector);
        factory.setAutomation(id, true, false, 1000, 51, until);
        vm.expectRevert(Factory.InvalidPolicy.selector);
        factory.setAutomation(id, true, false, 1000, 50, uint64(block.timestamp + 366 days));
        factory.setAutomation(id, true, false, 1000, 50, until);
        vm.stopPrank();
        vm.warp(until);
        _reject(id, proof, Factory.Inactive.selector);
        vm.prank(alice);
        factory.ejectPosition(id, alice);
        assertEq(positionManager.ownerOf(id), alice);
    }
}
