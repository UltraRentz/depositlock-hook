// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {DepositLockHook} from "../src/DepositLockHook.sol";

/// Shared setup and helpers for every DepositLock test suite.
abstract contract DepositLockFixture is Test, Deployers {
    using StateLibrary for IPoolManager;

    uint160 constant FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG;
    int24 constant MAX_PEG_DEVIATION = 50; // about 0.5% either side of 1.0
    uint24 constant FEE = 500; // 0.05%
    int24 constant SPACING = 1;

    DepositLockHook hook;
    MockERC20 token0;
    MockERC20 token1;

    address tenant = makeAddr("tenant");
    address tenant2 = makeAddr("tenant2");
    address landlord = makeAddr("landlord");
    address arbiter = makeAddr("arbiter");
    address stranger = makeAddr("stranger");
    address treasury = makeAddr("treasury");
    address guardian = makeAddr("guardian");

    uint256 constant DEPOSIT = 1_000e18;
    uint64 tenancyEnd;

    function setUp() public virtual {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();
        token0 = MockERC20(Currency.unwrap(currency0));
        token1 = MockERC20(Currency.unwrap(currency1));

        hook = _deployHook(0x4444);
        (key,) = initPool(currency0, currency1, IHooks(address(hook)), FEE, SPACING, SQRT_PRICE_1_1);
        _addBackgroundLiquidity(key);

        tenancyEnd = uint64(block.timestamp + 365 days);
        _fund(tenant, address(hook));
        _fund(tenant2, address(hook));
    }

    // ---------------- helpers ----------------

    function _deployHook(uint160 salt) internal returns (DepositLockHook h) {
        address addr = address(FLAGS ^ (salt << 144));
        deployCodeTo(
            "DepositLockHook.sol:DepositLockHook", abi.encode(manager, arbiter, treasury, guardian, MAX_PEG_DEVIATION), addr
        );
        h = DepositLockHook(addr);
    }

    /// Ordinary LPs, so swaps still work when the vault is empty or off peg.
    function _addBackgroundLiquidity(PoolKey memory k) internal {
        modifyLiquidityRouter.modifyLiquidity(
            k, ModifyLiquidityParams({tickLower: -600, tickUpper: 600, liquidityDelta: 1e21, salt: 0}), ZERO_BYTES
        );
    }

    function _fund(address who, address spender) internal {
        token0.mint(who, 10_000e18);
        vm.prank(who);
        token0.approve(spender, type(uint256).max);
    }

    function _deposit(address who) internal returns (uint256 id) {
        vm.prank(who);
        id = hook.deposit(DEPOSIT, landlord, tenancyEnd);
    }

    /// Alternate swap directions so trading generates fees without drifting the price.
    function _trade(uint256 rounds) internal {
        for (uint256 i; i < rounds; i++) {
            swap(key, false, -10e18, ZERO_BYTES);
            swap(key, true, -10e18, ZERO_BYTES);
        }
    }

    function _worth(address who) internal view returns (uint256) {
        return token0.balanceOf(who) + token1.balanceOf(who);
    }

    function _shares(uint256 id) internal view returns (uint256 shares) {
        (,,,,,, shares,) = hook.tenancies(id);
    }

    function _status(uint256 id) internal view returns (DepositLockHook.Status status) {
        (,,, status,,,,) = hook.tenancies(id);
    }

}
