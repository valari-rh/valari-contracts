// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {ValariKeeperGuard} from "../src/ValariKeeperGuard.sol";
import {ValariPositionAccount} from "../src/ValariPositionAccount.sol";
import {ValariStrategyFactory} from "../src/ValariStrategyFactory.sol";

/// Staging uses Robinhood mainnet. This script creates a separate factory and
/// its fixed implementation. It makes no writes to the existing contracts.
contract DeployValariStrategyFactory is Script {
    ValariKeeperGuard constant GUARD =
        ValariKeeperGuard(0xB234201E1C874AB7dEC01ff28C3560eB5059Ba46);
    address constant CATALOG = 0xACe224fcfa127c50bBFB6139c228040f2e83Bef3;

    function run() external returns (ValariStrategyFactory factory) {
        require(
            block.chainid == 4663 && vm.envUint("VALARI_DEPLOY_CHAIN_ID") == 4663, "Wrong chain"
        );
        address deployer = vm.envAddress("VALARI_DEPLOYER");
        require(deployer != address(0), "Missing deployer");
        require(
            address(GUARD).codehash
                    == 0x4eeb282a0cf34fd48dbf6dda51d9c0e5b6ff9515359723880fbea325d6de7f98
                && CATALOG.codehash
                    == 0xd2d20e1f77eb5bdf2b6c88089716b84ebc4f61967a844aab29130ec3d87bbfa3,
            "Staging dependencies changed"
        );
        require(
            address(GUARD.router()) == CATALOG && GUARD.router().keeper() == address(GUARD),
            "Wrong keeper configuration"
        );
        vm.startBroadcast();
        (, address sender,) = vm.readCallers();
        require(sender == deployer, "Wrong deployer");
        factory = new ValariStrategyFactory(GUARD);
        vm.stopBroadcast();
        ValariPositionAccount implementation = factory.implementation();
        require(
            address(factory).code.length <= 24576 && address(implementation).code.length <= 24576,
            "Runtime size"
        );
        require(
            factory.guard() == GUARD && address(factory.catalog()) == CATALOG
                && address(implementation.catalog()) == CATALOG
                && implementation.module() == address(factory) && factory.accountCount() == 0,
            "Factory wiring"
        );
        console2.log("Strategy factory", address(factory));
        console2.log("Account implementation", address(implementation));
    }
}
