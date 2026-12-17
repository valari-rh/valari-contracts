// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {ValariKeeperGuard} from "../src/ValariKeeperGuard.sol";
import {ValariAutoCompoundRouter} from "../src/ValariAutoCompoundRouter.sol";
import {ValariRouterV3} from "../src/ValariRouterV3.sol";

contract GuardTarget {
    address public owner = msg.sender;
    bytes32 public pool = keccak256("test pool");
    bool public reject;

    function setReject(bool value) external {
        reject = value;
    }

    function getPosition(uint256) external view returns (ValariRouterV3.PositionView memory p) {
        p.poolId = pool;
    }

    function compoundFees(uint256 id, ValariAutoCompoundRouter.CompoundParams calldata p)
        external
        view
        returns (uint128)
    {
        require(
            !reject && id == 17 && p.amount0Max == 10 && p.amount1Max == 20 && p.minLiquidity == 9
        );
        require(p.sqrtPriceMinX96 == 9951 && p.sqrtPriceMaxX96 == 10049 && p.deadline == 1300);
        return 12;
    }
}

contract ValariKeeperGuardTest is Test {
    GuardTarget target;
    ValariKeeperGuard guard;
    address gasWallet = makeAddr("operator");
    uint256 signerKey = 0x1234;

    function setUp() public {
        vm.warp(1000);
        target = new GuardTarget();
        guard = new ValariKeeperGuard(
            ValariAutoCompoundRouter(address(target)), gasWallet, vm.addr(signerKey)
        );
    }

    function _quote(address verifying, bytes32 pool) private view returns (bytes memory) {
        bytes32 hash = keccak256(
            abi.encode(
                block.chainid, verifying, address(target), pool, uint160(10000), uint64(1000)
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(signerKey, MessageHashUtils.toEthSignedMessageHash(hash));
        return abi.encodePacked(r, s, v);
    }

    function testGuardPinsBoundsAndRollsBackOnFailure() public {
        bytes memory sig = _quote(address(guard), target.pool());
        target.setReject(true);
        vm.prank(gasWallet);
        vm.expectRevert();
        guard.compound(17, 10000, 1000, sig, 10, 20, 9);
        assertEq(guard.lastRun(17), 0);
        target.setReject(false);
        vm.startPrank(gasWallet);
        assertEq(guard.compound(17, 10000, 1000, sig, 10, 20, 9), 12);
        vm.expectRevert(ValariKeeperGuard.Cooldown.selector);
        guard.compound(17, 10000, 1000, sig, 10, 20, 9);
    }

    function testGuardRejectsWrongActorDomainPoolAndPrice() public {
        bytes memory sig = _quote(address(guard), target.pool());
        bytes memory wrongDomain = _quote(address(this), target.pool());
        bytes memory wrongPool = _quote(address(guard), bytes32(0));
        vm.expectRevert(ValariKeeperGuard.Unauthorized.selector);
        guard.compound(17, 10000, 1000, sig, 10, 20, 9);
        vm.startPrank(gasWallet);
        vm.expectRevert(ValariKeeperGuard.Unauthorized.selector);
        guard.compound(17, 10000, 1000, wrongDomain, 10, 20, 9);
        vm.expectRevert(ValariKeeperGuard.Unauthorized.selector);
        guard.compound(17, 10000, 1000, wrongPool, 10, 20, 9);
        vm.expectRevert(ValariKeeperGuard.Unauthorized.selector);
        guard.compound(17, 10001, 1000, sig, 10, 20, 9);
        vm.chainId(block.chainid + 1);
        vm.expectRevert(ValariKeeperGuard.Unauthorized.selector);
        guard.compound(17, 10000, 1000, sig, 10, 20, 9);
    }

    function testGuardRejectsFutureAndOldQuotes() public {
        bytes memory sig = _quote(address(guard), target.pool());
        vm.startPrank(gasWallet);
        vm.warp(999);
        vm.expectRevert(ValariKeeperGuard.StaleQuote.selector);
        guard.compound(17, 10000, 1000, sig, 10, 20, 9);
        vm.warp(1301);
        vm.expectRevert(ValariKeeperGuard.StaleQuote.selector);
        guard.compound(17, 10000, 1000, sig, 10, 20, 9);
    }

    function testSeparateRolesRequired() public {
        vm.expectRevert(ValariKeeperGuard.InvalidConfiguration.selector);
        new ValariKeeperGuard(ValariAutoCompoundRouter(address(target)), gasWallet, gasWallet);
    }
}
