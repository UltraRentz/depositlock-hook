// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {DepositLockHookTest} from "./DepositLockHook.t.sol";
import {V4Quoter} from "@uniswap/v4-periphery/src/lens/V4Quoter.sol";
import {IV4Quoter} from "@uniswap/v4-periphery/src/interfaces/IV4Quoter.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

/// Routers price v4 pools with the V4Quoter, which simulates the swap
/// (hooks included) and reverts with the result. These tests check that
/// a quote matches the real swap exactly, with the vault's JIT liquidity live.
contract QuoterTest is DepositLockHookTest {
    V4Quoter quoter;

    function setUp() public override {
        super.setUp();
        quoter = new V4Quoter(manager);
    }

    function _check(bool zeroForOne, uint128 amountIn) internal {
        _deposit(tenant);
        (uint256 quoted,) = quoter.quoteExactInputSingle(
            IV4Quoter.QuoteExactSingleParams({
                poolKey: key, zeroForOne: zeroForOne, exactAmount: amountIn, hookData: ZERO_BYTES
            })
        );
        BalanceDelta d = swap(key, zeroForOne, -int256(uint256(amountIn)), ZERO_BYTES);
        int128 out = zeroForOne ? d.amount1() : d.amount0();
        assertEq(quoted, uint256(uint128(out)), "quote must equal executed swap");
    }

    function test_quoteMatchesSwap_zeroForOne() public { _check(true, 10e18); }
    function test_quoteMatchesSwap_oneForZero() public { _check(false, 10e18); }
}
