// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IStateView} from "@uniswap/v4-periphery/src/interfaces/IStateView.sol";
import {ValariRouterV3, IPermit2Source} from "../src/ValariRouterV3.sol";
import {ValariAutoCompoundRouter} from "../src/ValariAutoCompoundRouter.sol";

/// @notice Deploys a separate router with the same curated pools as Robinhood V3, initially closed.
/// @dev Use the Foundry CLI to select the sender. The sender starts as owner and fee recipient.
/// Keeper activation and opening pools are separate on-chain actions.
contract DeployValariAutoCompoundRouter is Script {
    using PoolIdLibrary for PoolKey;

    uint256 private constant ROBINHOOD_MAINNET_CHAIN_ID = 4663;
    ValariRouterV3 private constant REFERENCE_ROUTER =
        ValariRouterV3(0x4Fe8ccbc4Ac98D68b69DbF9c2fbc13F8BdCA915d);

    function run() external returns (ValariAutoCompoundRouter router) {
        require(
            vm.envUint("VALARI_DEPLOY_CHAIN_ID") == ROBINHOOD_MAINNET_CHAIN_ID
                && block.chainid == ROBINHOOD_MAINNET_CHAIN_ID,
            "Expected Robinhood mainnet (4663)"
        );
        address deployer = vm.envAddress("VALARI_DEPLOYER");
        require(deployer != address(0), "Missing deployer");

        string memory config = vm.readFile("config/robinhood-curated.json");
        require(vm.parseJsonUint(config, ".chainId") == block.chainid, "Wrong catalog chain");
        IPositionManager manager = IPositionManager(vm.parseJsonAddress(config, ".positionManager"));
        IStateView state = IStateView(vm.parseJsonAddress(config, ".stateView"));
        address poolManager = vm.parseJsonAddress(config, ".poolManager");
        address permit2 = vm.parseJsonAddress(config, ".permit2");
        address usdg = vm.parseJsonAddress(config, ".usdg");

        require(
            address(REFERENCE_ROUTER).code.length != 0
                && address(REFERENCE_ROUTER.positionManager()) == address(manager)
                && address(REFERENCE_ROUTER.stateView()) == address(state)
                && address(REFERENCE_ROUTER.poolManager()) == poolManager
                && address(REFERENCE_ROUTER.permit2()) == permit2
                && REFERENCE_ROUTER.usdg() == usdg,
            "V3 dependencies differ from catalog"
        );
        require(
            address(manager.poolManager()) == poolManager
                && address(state.poolManager()) == poolManager
                && address(IPermit2Source(address(manager)).permit2()) == permit2,
            "Wrong manager wiring"
        );
        PoolKey[] memory keys = abi.decode(vm.parseJsonBytes(config, ".poolKeysAbi"), (PoolKey[]));
        bytes32[] memory ids = vm.parseJsonBytes32Array(config, ".poolIds");
        require(keys.length == ids.length && ids.length != 0, "Pool list mismatch");
        _verifyCatalog(REFERENCE_ROUTER, ids);
        for (uint256 i; i < ids.length; ++i) {
            require(PoolId.unwrap(keys[i].toId()) == ids[i], "Pool key mismatch");
            require(!REFERENCE_ROUTER.depositsDisabled(ids[i]), "Pool closed on V3");
        }

        vm.startBroadcast();
        (, address sender,) = vm.readCallers();
        require(sender == deployer, "Foundry sender differs from deployer");
        router = new ValariAutoCompoundRouter(manager, state, usdg, keys, address(0));
        vm.stopBroadcast();

        require(address(router) != address(REFERENCE_ROUTER), "Router must be separate from V3");
        require(address(router).code.length <= 24_576, "Router runtime exceeds EIP-170");
        require(
            router.positionCount() == 0 && !router.positionKeeperOptedIn(0),
            "Expected empty manual-default router"
        );
        _verifyCatalog(router, ids);
        for (uint256 i; i < ids.length; ++i) {
            require(router.depositsDisabled(ids[i]), "Deployed pool must start closed");
        }
        require(
            router.positionManager() == manager && router.stateView() == state
                && address(router.poolManager()) == poolManager
                && address(router.permit2()) == permit2 && router.usdg() == usdg
                && router.COMMISSION_BPS() == REFERENCE_ROUTER.COMMISSION_BPS(),
            "Deployed configuration mismatch"
        );
        require(
            router.owner() == deployer && router.pendingOwner() == address(0)
                && router.feeRecipient() == deployer && router.keeper() == address(0),
            "Deployed roles mismatch"
        );
        console2.log("ValariAutoCompoundRouter:", address(router));
        console2.log("Pool count:", ids.length);
        console2.log("Runtime bytes:", address(router).code.length);
        console2.log("Existing V3 (unchanged):", address(REFERENCE_ROUTER));
        console2.log("Owner:", router.owner());
        console2.log("Commission recipient:", router.feeRecipient());
        console2.log("Keeper:", router.keeper());
    }

    function _verifyCatalog(ValariRouterV3 router, bytes32[] memory ids) private view {
        require(router.poolCount() == ids.length, "Catalog size mismatch");
        bytes32[] memory listed = router.getPoolIds(0, ids.length);
        require(listed.length == ids.length, "Catalog page incomplete");
        for (uint256 i; i < ids.length; ++i) {
            require(listed[i] == ids[i], "Catalog order mismatch");
        }
    }
}
