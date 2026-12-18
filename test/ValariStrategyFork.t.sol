// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {ValariStrategyFactory as Factory} from "../src/ValariStrategyFactory.sol";
import {ValariAutoCompoundRouter} from "../src/ValariAutoCompoundRouter.sol";
import {ValariKeeperGuard} from "../src/ValariKeeperGuard.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

/// Synthetic signer, gas wallet and balances on an isolated local fork only.
contract ValariStrategyForkTest is Test {
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address user = makeAddr("Strategy depositor");
    address outsider = makeAddr("Test operator");
    bytes32 constant GOOGL_POOL =
        0xd4ecb79fdc521d7725d22b33ed43cb4e47aa96bfad76aa29577e3151f723ac5e;

    modifier onlyFork() {
        vm.skip(!vm.envOr("RUN_ROBINHOOD_FORK", false));
        uint256 forkBlock = vm.envOr("ROBINHOOD_FORK_BLOCK", uint256(0));
        if (forkBlock == 0) vm.createSelectFork("robinhood");
        else vm.createSelectFork("robinhood", forkBlock);
        assertEq(block.chainid, 4663);
        _;
    }

    bytes32 constant PLTR_POOL = 0xee430ee1003e1985e1828a01b9a20dad67ad4302994fe2abb4a173de4ac54623;

    function testForkPLTRFromUSDG() public onlyFork {
        _run(PLTR_POOL, true);
    }

    function testForkGOOGLFromUSDG() public onlyFork {
        _run(GOOGL_POOL, false);
    }

    function testForkPLTRFromStock() public onlyFork {
        _run(PLTR_POOL, false);
    }

    function testForkGOOGLFromStock() public onlyFork {
        _run(GOOGL_POOL, true);
    }

    function _run(bytes32 pool, bool below) private {
        ValariAutoCompoundRouter target =
            ValariAutoCompoundRouter(0xACe224fcfa127c50bBFB6139c228040f2e83Bef3);
        (address signer, uint256 testKey) = makeAddrAndKey("fork test signer");
        ValariKeeperGuard guard = new ValariKeeperGuard(target, outsider, signer);
        vm.prank(target.owner());
        target.setKeeper(address(guard));
        Factory factory = Factory(
            deployCode("ValariStrategyFactory.sol:ValariStrategyFactory", abi.encode(guard))
        );
        PoolKey memory key = target.getPoolKey(pool);
        (uint160 price, int24 tick,,) = target.stateView().getSlot0(PoolId.wrap(pool));
        int24 center = (tick / key.tickSpacing) * key.tickSpacing;
        IERC20 coin = IERC20(Currency.unwrap(below ? key.currency0 : key.currency1));
        uint128 amount = address(coin) == USDG ? 2e6 : 0.01 ether;
        deal(address(coin), user, amount * 2);
        vm.startPrank(user);
        coin.approve(address(factory), amount);
        (uint256 id,,,) = factory.openStrategy(
            pool,
            below ? amount : 0,
            below ? 0 : amount,
            center + (below ? int24(600) : int24(-1200)),
            center + (below ? int24(1200) : int24(-600)),
            1,
            price,
            price,
            block.timestamp,
            false,
            1000,
            50,
            uint64(block.timestamp + 90 days)
        );
        vm.stopPrank();
        address account = factory.getPosition(id).nftOwner;
        Factory.Sample[] memory proof = new Factory.Sample[](7);
        uint64 start = uint64(block.timestamp);
        for (uint64 i; i < 7; ++i) {
            uint64 at = start + i * 300;
            bytes32 hash = keccak256(
                abi.encode(block.chainid, address(guard), address(target), pool, price, at)
            );
            (uint8 v, bytes32 r, bytes32 s) =
                vm.sign(testKey, MessageHashUtils.toEthSignedMessageHash(hash));
            proof[i] = Factory.Sample(price, at, abi.encodePacked(r, s, v));
        }
        vm.warp(start + 1800);
        vm.prank(outsider);
        uint256 beforeGas = gasleft();
        uint256 next = factory.runAutomation(id, true, proof);
        emit log_named_uint("Rebalance execution gas", beforeGas - gasleft());
        assertTrue(factory.getPosition(id).closed);
        assertTrue(factory.getPosition(next).inRange);
        assertEq(factory.getPosition(next).nftOwner, account);
        assertEq(factory.getPosition(next).owner, user);
        vm.prank(user);
        factory.exitPosition(next, 0, 0, block.timestamp);
        assertTrue(factory.getPosition(next).closed);
    }
}
