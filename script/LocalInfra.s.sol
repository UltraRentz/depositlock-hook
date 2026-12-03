// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

/// @notice Local rehearsal only: stands up a PoolManager and Uniswap's test routers on Anvil,
///         so DeployTestnet can be tried locally with POOL_MANAGER / SWAP_ROUTER / LP_ROUTER set.
contract LocalInfra is Script {
    function run() external {
        vm.startBroadcast();
        (, address me,) = vm.readCallers();
        PoolManager manager = new PoolManager(me);
        PoolSwapTest swapRouter = new PoolSwapTest(manager);
        PoolModifyLiquidityTest lpRouter = new PoolModifyLiquidityTest(manager);
        vm.stopBroadcast();
        console2.log("POOL_MANAGER=", address(manager));
        console2.log("SWAP_ROUTER=", address(swapRouter));
        console2.log("LP_ROUTER=", address(lpRouter));
    }
}
