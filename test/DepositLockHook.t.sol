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

import {DepositLockFixture} from "./Fixture.sol";

contract DepositLockHookTest is DepositLockFixture {
    using StateLibrary for IPoolManager;

    // ---------------- setup ----------------

    function test_hookRegistersOnePoolOnly() public {
        assertTrue(hook.poolSet());
        vm.expectRevert();
        initPool(currency0, currency1, IHooks(address(hook)), 3000, SPACING, SQRT_PRICE_1_1);
    }

    // ---------------- deposits ----------------

    function test_deposit_recordsTenancyAndMintsShares() public {
        uint256 id = _deposit(tenant);
        (address t, address l, uint64 end, DepositLockHook.Status status,,, uint256 shares, uint256 principal) =
            hook.tenancies(id);
        assertEq(t, tenant);
        assertEq(l, landlord);
        assertEq(end, tenancyEnd);
        assertEq(uint8(status), uint8(DepositLockHook.Status.Active));
        assertEq(principal, DEPOSIT);
        assertEq(shares, hook.totalShares());
        assertEq(hook.totalAssets(), DEPOSIT);
        assertApproxEqAbs(hook.valueOf(id), DEPOSIT, 1);
    }

    function test_deposit_validations() public {
        vm.startPrank(tenant);
        vm.expectRevert(DepositLockHook.ZeroAmount.selector);
        hook.deposit(0, landlord, tenancyEnd);
        vm.expectRevert(DepositLockHook.ZeroAddress.selector);
        hook.deposit(DEPOSIT, address(0), tenancyEnd);
        vm.expectRevert(DepositLockHook.TenancyEndInPast.selector);
        hook.deposit(DEPOSIT, landlord, uint64(block.timestamp));
        vm.stopPrank();
    }

    // ---------------- active management ----------------

    function test_swap_withEmptyVault_usesPoolLiquidity() public {
        swap(key, true, -10e18, ZERO_BYTES);
        assertEq(hook.totalAssets(), 0);
    }

    function test_jit_earnsFeesForTheVault() public {
        _deposit(tenant);
        _trade(10);
        uint256 assets = hook.totalAssets();
        assertGt(assets, DEPOSIT, "vault should earn swap fees");
        emit log_named_decimal_uint("vault value after 20 swaps", assets, 18);
    }

    function test_jit_leavesNoPositionInPoolBetweenSwaps() public {
        _deposit(tenant);
        // Trader buys token0: the vault quotes its token0 in the range [1, 3] above the price.
        swap(key, false, -10e18, ZERO_BYTES);
        // Everything the vault owns is back in the hook as plain token balances.
        (uint128 liquidity,,) =
            manager.getPositionInfo(key.toId(), address(hook), 1, 3, keccak256("DepositLock.JIT"));
        assertEq(liquidity, 0);
        assertGt(token1.balanceOf(address(hook)), 0, "the swap rebalanced part of the vault into token1");
        assertApproxEqRel(hook.totalAssets(), DEPOSIT, 0.001e18);
    }

    function test_jit_skippedWhenOffPeg() public {
        // Second pool and hook, initialised well away from the peg.
        DepositLockHook offPegHook = _deployHook(0x5555);
        (PoolKey memory offKey,) = initPool(
            currency0, currency1, IHooks(address(offPegHook)), FEE, SPACING, TickMath.getSqrtPriceAtTick(200)
        );
        modifyLiquidityRouter.modifyLiquidity(
            offKey,
            ModifyLiquidityParams({tickLower: -1000, tickUpper: 1000, liquidityDelta: 1e21, salt: 0}),
            ZERO_BYTES
        );
        _fund(tenant, address(offPegHook));
        vm.prank(tenant);
        offPegHook.deposit(DEPOSIT, landlord, tenancyEnd);

        // Small swaps keep the price near tick 200, well outside the 50-tick band.
        swap(offKey, true, -1e18, ZERO_BYTES);
        swap(offKey, false, -1e18, ZERO_BYTES);
        (, int24 tick,,) = manager.getSlot0(offKey.toId());
        assertGt(tick, MAX_PEG_DEVIATION, "test setup: price must still be off peg");

        assertEq(offPegHook.totalAssets(), DEPOSIT, "vault must not trade off peg");
        assertEq(token1.balanceOf(address(offPegHook)), 0);
    }

    function test_lateDepositor_doesNotTakeEarlierYield() public {
        uint256 early = _deposit(tenant);
        _trade(10);
        uint256 late = _deposit(tenant2);
        assertLt(_shares(late), _shares(early), "same deposit buys fewer shares once yield has accrued");
        assertApproxEqAbs(hook.valueOf(late), DEPOSIT, 2);
        assertGt(hook.valueOf(early), DEPOSIT);
    }

    // ---------------- route 1: mutual sign-off ----------------

    function test_mutualSignOff_splitsYield60_20_15_noAgent() public {
        uint256 id = _deposit(tenant);
        _trade(10);
        uint256 yield_ = hook.valueOf(id) - DEPOSIT;
        assertGt(yield_, 0, "trading should produce yield");
        uint256 before = _worth(tenant);

        vm.prank(tenant);
        hook.approveRelease(id);
        assertTrue(hook.isLocked(id), "one approval must not release");
        vm.prank(landlord);
        hook.approveRelease(id);

        assertFalse(hook.isLocked(id));
        // No agent: the agent's 5% stays with the tenant (60% + 5%).
        assertApproxEqAbs(_worth(tenant) - before, DEPOSIT + yield_ * 65 / 100, 4, "tenant: principal + 65%");
        assertApproxEqAbs(_worth(landlord), yield_ * 20 / 100, 4, "landlord: 20% of yield");
        assertApproxEqAbs(_worth(treasury), yield_ * 15 / 100, 4, "UltraRentz: 15% of yield");
        assertEq(hook.totalShares(), 0);
    }

    function test_withAgent_splitsYield60_20_15_5() public {
        address agent = makeAddr("agent");
        vm.prank(tenant);
        uint256 id = hook.depositWithAgent(tenant, DEPOSIT, landlord, agent, tenancyEnd);
        assertEq(hook.agentOf(id), agent);
        _trade(10);
        uint256 yield_ = hook.valueOf(id) - DEPOSIT;
        assertGt(yield_, 0);
        uint256 before = _worth(tenant);

        vm.prank(tenant);
        hook.approveRelease(id);
        vm.prank(landlord);
        hook.approveRelease(id);

        assertApproxEqAbs(_worth(tenant) - before, DEPOSIT + yield_ * 60 / 100, 4, "tenant: principal + 60%");
        assertApproxEqAbs(_worth(landlord), yield_ * 20 / 100, 4, "landlord: 20%");
        assertApproxEqAbs(_worth(treasury), yield_ * 15 / 100, 4, "UltraRentz: 15%");
        assertApproxEqAbs(_worth(agent), yield_ * 5 / 100, 4, "letting agent: 5%");
    }

    function test_agent_cannotBeTenantOrLandlord() public {
        vm.prank(tenant);
        vm.expectRevert(DepositLockHook.NotParty.selector);
        hook.depositWithAgent(tenant, DEPOSIT, landlord, landlord, tenancyEnd);
        vm.prank(tenant);
        vm.expectRevert(DepositLockHook.NotParty.selector);
        hook.depositWithAgent(tenant, DEPOSIT, landlord, tenant, tenancyEnd);
    }

    function test_agent_getsNothingFromPrincipal() public {
        address agent = makeAddr("agent");
        vm.prank(tenant);
        uint256 id = hook.depositWithAgent(tenant, DEPOSIT, landlord, agent, tenancyEnd);
        vm.prank(tenant);
        hook.approveRelease(id);
        vm.prank(landlord);
        hook.approveRelease(id);
        assertEq(_worth(agent), 0, "no yield, so no agent fee");
    }

    function test_noYield_meansNoFees() public {
        uint256 id = _deposit(tenant);
        uint256 before = _worth(tenant);
        vm.prank(tenant);
        hook.approveRelease(id);
        vm.prank(landlord);
        hook.approveRelease(id);
        assertApproxEqAbs(_worth(tenant) - before, DEPOSIT, 1);
        assertEq(_worth(treasury), 0);
        assertEq(_worth(landlord), 0);
    }

    // ---------------- depositFor ----------------

    function test_depositFor_landlordPaysTenantOwns() public {
        _fund(landlord, address(hook));
        uint256 landlordBefore = token0.balanceOf(landlord);
        vm.prank(landlord);
        uint256 id = hook.depositFor(tenant, DEPOSIT, landlord, tenancyEnd);

        (address t, address l,,,,,,) = hook.tenancies(id);
        assertEq(t, tenant);
        assertEq(l, landlord);
        assertEq(landlordBefore - token0.balanceOf(landlord), DEPOSIT, "the caller pays");

        // The tenant, not the payer, controls the tenant's release rights.
        vm.warp(uint256(tenancyEnd) + hook.CLAIM_WINDOW() + 1);
        vm.prank(landlord);
        vm.expectRevert(DepositLockHook.NotTenant.selector);
        hook.releaseUnclaimed(id);
        uint256 tenantBefore = _worth(tenant);
        vm.prank(tenant);
        hook.releaseUnclaimed(id);
        assertApproxEqAbs(_worth(tenant) - tenantBefore, DEPOSIT, 1);
    }

    function test_depositFor_rejectsTenantAsLandlord() public {
        vm.prank(tenant);
        vm.expectRevert(DepositLockHook.NotParty.selector);
        hook.depositFor(landlord, DEPOSIT, landlord, tenancyEnd);
    }

    function test_approveRelease_revertsForStranger() public {
        uint256 id = _deposit(tenant);
        vm.prank(stranger);
        vm.expectRevert(DepositLockHook.NotParty.selector);
        hook.approveRelease(id);
    }

    // ---------------- route 2: no claim ----------------

    function test_releaseUnclaimed_afterWindow() public {
        uint256 id = _deposit(tenant);
        uint256 before = _worth(tenant);
        vm.warp(uint256(tenancyEnd) + hook.CLAIM_WINDOW() + 1);
        vm.prank(tenant);
        hook.releaseUnclaimed(id);
        assertApproxEqAbs(_worth(tenant) - before, DEPOSIT, 1);
    }

    function test_releaseUnclaimed_revertsInsideWindow() public {
        uint256 id = _deposit(tenant);
        vm.warp(uint256(tenancyEnd) + hook.CLAIM_WINDOW());
        vm.prank(tenant);
        vm.expectRevert(DepositLockHook.ClaimWindowOpen.selector);
        hook.releaseUnclaimed(id);
    }

    function test_releaseUnclaimed_revertsForLandlord() public {
        uint256 id = _deposit(tenant);
        vm.warp(uint256(tenancyEnd) + hook.CLAIM_WINDOW() + 1);
        vm.prank(landlord);
        vm.expectRevert(DepositLockHook.NotTenant.selector);
        hook.releaseUnclaimed(id);
    }

    // ---------------- route 3: dispute ----------------

    function test_claim_blocksOtherRoutes() public {
        uint256 id = _deposit(tenant);
        vm.prank(landlord);
        hook.raiseClaim(id);
        assertEq(uint8(_status(id)), uint8(DepositLockHook.Status.Disputed));

        vm.warp(uint256(tenancyEnd) + hook.CLAIM_WINDOW() + 1);
        vm.prank(tenant);
        vm.expectRevert(abi.encodeWithSelector(DepositLockHook.NotActive.selector, id));
        hook.releaseUnclaimed(id);
        vm.prank(tenant);
        vm.expectRevert(abi.encodeWithSelector(DepositLockHook.NotActive.selector, id));
        hook.approveRelease(id);
    }

    function test_claim_revertsAfterWindow() public {
        uint256 id = _deposit(tenant);
        vm.warp(uint256(tenancyEnd) + hook.CLAIM_WINDOW() + 1);
        vm.prank(landlord);
        vm.expectRevert(DepositLockHook.ClaimWindowClosed.selector);
        hook.raiseClaim(id);
    }

    function test_claim_revertsForNonLandlord() public {
        uint256 id = _deposit(tenant);
        vm.prank(tenant);
        vm.expectRevert(DepositLockHook.NotLandlord.selector);
        hook.raiseClaim(id);
    }

    function test_arbiter_splitsDeposit() public {
        uint256 id = _deposit(tenant);
        vm.prank(landlord);
        hook.raiseClaim(id);
        uint256 tenantBefore = _worth(tenant);

        vm.prank(arbiter);
        hook.resolveDispute(id, 3_000); // 30% to landlord

        assertApproxEqAbs(_worth(landlord), DEPOSIT * 30 / 100, 2);
        assertApproxEqAbs(_worth(tenant) - tenantBefore, DEPOSIT * 70 / 100, 2);
        assertFalse(hook.isLocked(id));
    }

    function test_arbiter_awardComesFromPrincipal_yieldStillSplit() public {
        uint256 id = _deposit(tenant);
        _trade(10);
        uint256 yield_ = hook.valueOf(id) - DEPOSIT;
        vm.prank(landlord);
        hook.raiseClaim(id);
        uint256 tenantBefore = _worth(tenant);

        vm.prank(arbiter);
        hook.resolveDispute(id, 3_000);

        assertApproxEqAbs(_worth(landlord), DEPOSIT * 30 / 100 + yield_ * 20 / 100, 4);
        assertApproxEqAbs(_worth(tenant) - tenantBefore, DEPOSIT * 70 / 100 + yield_ * 65 / 100, 4);
        assertApproxEqAbs(_worth(treasury), yield_ * 15 / 100, 4);
    }

    function test_arbiter_guards() public {
        uint256 id = _deposit(tenant);

        vm.prank(arbiter);
        vm.expectRevert(abi.encodeWithSelector(DepositLockHook.NotDisputed.selector, id));
        hook.resolveDispute(id, 0);

        vm.prank(landlord);
        hook.raiseClaim(id);

        vm.prank(stranger);
        vm.expectRevert(DepositLockHook.NotArbiter.selector);
        hook.resolveDispute(id, 0);

        vm.prank(arbiter);
        vm.expectRevert(DepositLockHook.InvalidSplit.selector);
        hook.resolveDispute(id, 10_001);
    }

    function test_releasedTenancy_cannotBePaidTwice() public {
        uint256 id = _deposit(tenant);
        vm.prank(tenant);
        hook.approveRelease(id);
        vm.prank(landlord);
        hook.approveRelease(id);

        vm.warp(uint256(tenancyEnd) + hook.CLAIM_WINDOW() + 1);
        vm.prank(tenant);
        vm.expectRevert(abi.encodeWithSelector(DepositLockHook.NotActive.selector, id));
        hook.releaseUnclaimed(id);
    }

    function test_neverSellsBelowPar() public {
        _deposit(tenant);
        // Push the price below 1.0 but keep it inside the peg band.
        swap(key, true, -1e18, ZERO_BYTES);
        (, int24 tick,,) = manager.getSlot0(key.toId());
        assertLt(tick, 0);
        assertGt(tick, -MAX_PEG_DEVIATION);

        // A trader now buying token0 below par must not be filled by the vault: its range starts
        // at par, so this small swap never reaches it. The only cost is Uniswap's add/remove
        // rounding (at most 2 wei), never a below-par fill.
        uint256 before = hook.totalAssets();
        swap(key, false, -1e17, ZERO_BYTES);
        assertGe(hook.totalAssets() + 2, before, "no below-par fill, only rounding dust");
        (, int24 tickAfter,,) = manager.getSlot0(key.toId());
        assertLt(tickAfter, 0, "swap stayed below par, so the vault was never touched");
    }

    function test_belowPar_bigSwapFillsVaultOnlyFromPar() public {
        _deposit(tenant);
        swap(key, true, -1e18, ZERO_BYTES); // price below par
        uint256 before = hook.totalAssets();
        // A large buy pushes the price up through par; the vault only sells token0 at par or above.
        swap(key, false, -5e18, ZERO_BYTES);
        assertGt(hook.totalAssets(), before, "vault filled at par or better and earned");
    }

    // ---------------- fuzz ----------------

    /// Two tenants, any deposit sizes, any trading: the vault always pays out
    /// everything it holds (minus rounding dust) and never less than it was given.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_vaultIsSolvent(uint96 a, uint96 b, uint8 rounds) public {
        uint256 amountA = bound(uint256(a), 1e18, 5_000e18);
        uint256 amountB = bound(uint256(b), 1e18, 5_000e18);
        rounds = uint8(bound(rounds, 0, 8));

        vm.prank(tenant);
        uint256 idA = hook.deposit(amountA, landlord, tenancyEnd);
        _trade(rounds);
        vm.prank(tenant2);
        uint256 idB = hook.deposit(amountB, landlord, tenancyEnd);
        _trade(rounds);

        uint256 beforeA = _worth(tenant);
        uint256 beforeB = _worth(tenant2);
        vm.warp(uint256(tenancyEnd) + hook.CLAIM_WINDOW() + 1);
        vm.prank(tenant);
        hook.releaseUnclaimed(idA);
        vm.prank(tenant2);
        hook.releaseUnclaimed(idB);

        assertGe(_worth(tenant) - beforeA + 2, amountA, "tenant A lost principal");
        assertGe(_worth(tenant2) - beforeB + 2, amountB, "tenant B lost principal");
        assertLt(hook.totalAssets(), 1e9, "vault should be empty apart from dust");
    }
}
