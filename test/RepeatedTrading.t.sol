// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {DepositLockFixture} from "./Fixture.sol";
/// Regression: the vault must keep earning across many round trips, not only the first.
contract RepeatedTradingTest is DepositLockFixture {
    function test_vaultKeepsEarningAcrossRounds() public {
        uint256 id = _deposit(tenant);
        _trade(5);
        uint256 v1 = hook.valueOf(id);
        _trade(5);
        uint256 v2 = hook.valueOf(id);
        _trade(5);
        uint256 v3 = hook.valueOf(id);
        assertGt(v2, v1, "second round must earn");
        assertGt(v3, v2, "third round must earn");
    }
}
