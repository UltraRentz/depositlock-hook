// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {DepositLockHook} from "../src/DepositLockHook.sol";

/// @notice Deploys Uniswap v4, two mock stablecoins and DepositLock to a local
///         Anvil chain, then runs one tenancy end to end:
///         deposit -> trading earns yield -> mutual sign-off pays the tenant.
///
/// Run:  anvil
///       forge script script/DeployLocal.s.sol --rpc-url http://127.0.0.1:8545 --broadcast
contract DeployLocal is Script {
    // Anvil's default funded accounts (public test keys, local use only).
    uint256 constant TENANT_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
    uint256 constant LANDLORD_KEY = 0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d;

    int24 constant MAX_PEG_DEVIATION = 50;
    uint24 constant FEE = 500;
    int24 constant SPACING = 1;
    uint256 constant DEPOSIT = 750e18;

    function run() external {
        address tenant = vm.addr(TENANT_KEY);
        address landlord = vm.addr(LANDLORD_KEY);
        address arbiter = tenant; // demo only: a real deployment uses the dispute contract
        address treasury = vm.addr(0x7EA5); // demo UltraRentz treasury

        vm.startBroadcast(TENANT_KEY);

        // 1. Uniswap v4 core and test routers
        PoolManager manager = new PoolManager(tenant);
        PoolModifyLiquidityTest lpRouter = new PoolModifyLiquidityTest(manager);
        PoolSwapTest swapRouter = new PoolSwapTest(manager);

        // 2. Two mock euro stablecoins, sorted so token0 < token1
        MockERC20 a = new MockERC20("Mock EURC", "mEURC", 18);
        MockERC20 b = new MockERC20("Mock EUR Stable", "mEURS", 18);
        (MockERC20 token0, MockERC20 token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(tenant, 1_000_000e18);
        token1.mint(tenant, 1_000_000e18);

        // 3. Mine an address whose low bits carry the hook's permission flags, deploy with CREATE2
        uint160 flags = uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG);
        bytes memory args = abi.encode(IPoolManager(address(manager)), arbiter, treasury, treasury, MAX_PEG_DEVIATION);
        (address hookAddress, bytes32 salt) =
            HookMiner.find(CREATE2_FACTORY, flags, type(DepositLockHook).creationCode, args);
        DepositLockHook hook =
            new DepositLockHook{salt: salt}(IPoolManager(address(manager)), arbiter, treasury, treasury, MAX_PEG_DEVIATION);
        require(address(hook) == hookAddress, "hook address mismatch");

        // 4. Pool at price 1.0 with some ordinary LP liquidity
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: FEE,
            tickSpacing: SPACING,
            hooks: IHooks(address(hook))
        });
        manager.initialize(key, TickMath.getSqrtPriceAtTick(0));
        token0.approve(address(lpRouter), type(uint256).max);
        token1.approve(address(lpRouter), type(uint256).max);
        lpRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: -600, tickUpper: 600, liquidityDelta: 1e21, salt: 0}), ""
        );

        // 5. Tenant deposits 750 for a 12-month tenancy
        token0.approve(address(hook), type(uint256).max);
        uint256 id = hook.deposit(DEPOSIT, landlord, uint64(block.timestamp + 365 days));

        // 6. Traders swap both ways; the vault lends just in time and earns fees
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        PoolSwapTest.TestSettings memory settings = PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        for (uint256 i; i < 5; i++) {
            swapRouter.swap(
                key,
                SwapParams({zeroForOne: false, amountSpecified: -10e18, sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1}),
                settings,
                ""
            );
            swapRouter.swap(
                key,
                SwapParams({zeroForOne: true, amountSpecified: -10e18, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
                settings,
                ""
            );
        }
        uint256 valueAfterTrading = hook.valueOf(id);

        // 7. Tenant signs off
        hook.approveRelease(id);
        vm.stopBroadcast();

        // 8. Landlord signs off: the deposit plus yield goes to the tenant
        vm.startBroadcast(LANDLORD_KEY);
        hook.approveRelease(id);
        vm.stopBroadcast();

        console2.log("PoolManager      ", address(manager));
        console2.log("DepositLockHook  ", address(hook));
        console2.log("token0 (deposit) ", address(token0));
        console2.log("token1           ", address(token1));
        console2.log("Tenancy id       ", id);
        console2.log("Deposited (wei)  ", DEPOSIT);
        console2.log("Value after swaps", valueAfterTrading);
        console2.log("Locked after sign-off?", hook.isLocked(id));
        console2.log("Landlord yield (wei)", token0.balanceOf(landlord) + token1.balanceOf(landlord));
        console2.log("UltraRentz fee (wei)", token0.balanceOf(treasury) + token1.balanceOf(treasury));
    }
}
