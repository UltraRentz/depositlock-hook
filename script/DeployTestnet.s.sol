// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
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

/// @notice Shared settings for the testnet scripts. Defaults are Uniswap's official
///         Unichain Sepolia (chain 1301) deployments; override any of them with env vars.
abstract contract TestnetConfig is Script {
    address constant UNICHAIN_SEPOLIA_POOL_MANAGER = 0x00B036B58a818B1BC34d502D3fE730Db729e62AC;
    address constant UNICHAIN_SEPOLIA_SWAP_ROUTER = 0x9140a78c1A137c7fF1c151EC8231272aF78a99A4;
    address constant UNICHAIN_SEPOLIA_LP_ROUTER = 0x5fa728C0A5cfd51BEe4B060773f50554c0C8A7AB;

    /// Demo landlord: a publicly known Anvil test key, used ONLY to sign an off-chain release
    /// approval on testnet. It never needs gas and must never hold real funds.
    uint256 constant DEMO_LANDLORD_KEY = 0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d;

    int24 constant MAX_PEG_DEVIATION = 50;
    uint24 constant FEE = 500;
    int24 constant SPACING = 1;
    uint256 constant DEPOSIT = 750e18;

    function poolManager() internal view returns (IPoolManager) {
        return IPoolManager(vm.envOr("POOL_MANAGER", UNICHAIN_SEPOLIA_POOL_MANAGER));
    }

    function swapRouter() internal view returns (PoolSwapTest) {
        return PoolSwapTest(vm.envOr("SWAP_ROUTER", UNICHAIN_SEPOLIA_SWAP_ROUTER));
    }

    function lpRouter() internal view returns (PoolModifyLiquidityTest) {
        return PoolModifyLiquidityTest(vm.envOr("LP_ROUTER", UNICHAIN_SEPOLIA_LP_ROUTER));
    }

    function _swaps(PoolKey memory key, uint256 rounds, int256 size) internal {
        PoolSwapTest.TestSettings memory s = PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        for (uint256 i; i < rounds; i++) {
            swapRouter().swap(
                key,
                SwapParams({zeroForOne: false, amountSpecified: -size, sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1}),
                s,
                ""
            );
            swapRouter().swap(
                key,
                SwapParams({zeroForOne: true, amountSpecified: -size, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
                s,
                ""
            );
        }
    }
}

/// @notice Step 1: deploy two test stablecoins and DepositLock against the official PoolManager,
///         create the pool, add background liquidity, open a 750 deposit and run swaps.
///         The deposit stays live so it can be shown, then released with ReleaseTestnet.
///
/// forge script script/DeployTestnet.s.sol:DeployTestnet \
///   --rpc-url https://sepolia.unichain.org --account depositlock --broadcast
contract DeployTestnet is TestnetConfig {
    function run() external returns (DepositLockHook hook, PoolKey memory key, uint256 id) {
        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        address landlord = vm.addr(DEMO_LANDLORD_KEY);
        address treasury = vm.envOr("TREASURY", address(uint160(uint256(keccak256("UltraRentz demo treasury")))));
        address arbiter = deployer; // demo only; production uses a multisig / jury contract
        address guardian = deployer; // demo only; production uses the UltraRentz multisig
        IPoolManager manager = poolManager();

        // 1. Test stablecoins, sorted so token0 < token1
        MockERC20 a = new MockERC20("UltraRentz Test GBP", "tGBP", 18);
        MockERC20 b = new MockERC20("UltraRentz Test GBP Stable", "tGBPS", 18);
        (MockERC20 token0, MockERC20 token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(deployer, 1_000_000e18);
        token1.mint(deployer, 1_000_000e18);

        // 2. Hook address mined for its permission bits, deployed via the CREATE2 deployer
        uint160 flags = uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG);
        bytes memory args = abi.encode(manager, arbiter, treasury, guardian, MAX_PEG_DEVIATION);
        (address mined, bytes32 salt) = HookMiner.find(CREATE2_FACTORY, flags, type(DepositLockHook).creationCode, args);
        hook = new DepositLockHook{salt: salt}(manager, arbiter, treasury, guardian, MAX_PEG_DEVIATION);
        require(address(hook) == mined, "hook address mismatch");

        // 3. Pool at 1.0 with ordinary LP liquidity
        key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: FEE,
            tickSpacing: SPACING,
            hooks: IHooks(address(hook))
        });
        manager.initialize(key, TickMath.getSqrtPriceAtTick(0));
        token0.approve(address(lpRouter()), type(uint256).max);
        token1.approve(address(lpRouter()), type(uint256).max);
        lpRouter().modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: -600, tickUpper: 600, liquidityDelta: 1e21, salt: 0}), ""
        );

        // 4. Tenant (the deployer) deposits 750 for a 12-month tenancy
        token0.approve(address(hook), type(uint256).max);
        id = hook.deposit(DEPOSIT, landlord, uint64(block.timestamp + 365 days));

        // 5. Swaps both ways: the vault adds liquidity just in time and earns fees
        token0.approve(address(swapRouter()), type(uint256).max);
        token1.approve(address(swapRouter()), type(uint256).max);
        _swaps(key, 5, 10e18);
        vm.stopBroadcast();

        console2.log("=== DepositLock on testnet ===");
        console2.log("Hook (DepositLock):", address(hook));
        console2.log("token0:", address(token0));
        console2.log("token1:", address(token1));
        console2.log("Tenant (you):", deployer);
        console2.log("Demo landlord:", landlord);
        console2.log("UltraRentz treasury:", treasury);
        console2.log("Tenancy id:", id);
        console2.log("Deposited (wei):", DEPOSIT);
        console2.log("Value after swaps (wei):", hook.valueOf(id));
        console2.log("Next: HOOK=<hook address> forge script script/DeployTestnet.s.sol:ReleaseTestnet ...");
    }
}

/// @notice Optional: more swaps on the live pool, to show the deposit's value growing.
/// HOOK=0x... forge script script/DeployTestnet.s.sol:TradeTestnet --rpc-url ... --account depositlock --broadcast
contract TradeTestnet is TestnetConfig {
    function run() external {
        DepositLockHook hook = DepositLockHook(vm.envAddress("HOOK"));
        uint256 id = vm.envOr("TENANCY_ID", uint256(1));
        PoolKey memory key = _keyOf(hook);
        uint256 before = hook.valueOf(id);
        vm.startBroadcast();
        _swaps(key, vm.envOr("ROUNDS", uint256(5)), 10e18);
        vm.stopBroadcast();
        console2.log("Value before (wei):", before);
        console2.log("Value after  (wei):", hook.valueOf(id));
    }

    function _keyOf(DepositLockHook hook) internal view returns (PoolKey memory key) {
        (Currency c0, Currency c1, uint24 fee, int24 spacing, IHooks hooks) = hook.poolKey();
        key = PoolKey({currency0: c0, currency1: c1, fee: fee, tickSpacing: spacing, hooks: hooks});
    }
}

/// @notice Step 2: release the deposit by mutual sign-off. The tenant approves on-chain;
///         the landlord signs an EIP-712 approval off-chain, which the tenant relays,
///         so the landlord never needs gas. Principal + 60% of yield goes to the tenant.
/// HOOK=0x... forge script script/DeployTestnet.s.sol:ReleaseTestnet --rpc-url ... --account depositlock --broadcast
contract ReleaseTestnet is TestnetConfig {
    function run() external {
        DepositLockHook hook = DepositLockHook(vm.envAddress("HOOK"));
        uint256 id = vm.envOr("TENANCY_ID", uint256(1));
        address landlord = vm.addr(DEMO_LANDLORD_KEY);

        // Landlord signs off-chain.
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 structHash = keccak256(abi.encode(hook.RELEASE_TYPEHASH(), id, landlord, hook.nonces(landlord), deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", hook.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(DEMO_LANDLORD_KEY, digest);

        uint256 value = hook.valueOf(id);
        vm.startBroadcast();
        hook.approveRelease(id); // tenant
        hook.approveReleaseWithSig(id, landlord, deadline, abi.encodePacked(r, s, v)); // landlord, relayed
        vm.stopBroadcast();

        console2.log("Released tenancy:", id);
        console2.log("Value at release (wei):", value);
        console2.log("Still locked?", hook.isLocked(id));
    }
}
