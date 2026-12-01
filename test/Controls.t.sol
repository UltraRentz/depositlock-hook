// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {DepositLockFixture} from "./Fixture.sol";
import {DepositLockHook} from "../src/DepositLockHook.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// Guardian pause and EIP-712 signed release approvals.
contract ControlsTest is DepositLockFixture {
    uint256 constant TENANT_PK = 0xA11CE;
    uint256 constant LANDLORD_PK = 0xB0B;
    address signerTenant;
    address signerLandlord;

    // secp256k1 order, for building a malleated (high-s) signature.
    uint256 constant N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    function _signerTenancy() internal returns (uint256 id) {
        signerTenant = vm.addr(TENANT_PK);
        signerLandlord = vm.addr(LANDLORD_PK);
        _fund(signerTenant, address(hook));
        vm.prank(signerTenant);
        id = hook.deposit(DEPOSIT, signerLandlord, tenancyEnd);
    }

    function _sign(uint256 pk, uint256 id, uint256 deadline) internal view returns (bytes memory) {
        address who = vm.addr(pk);
        bytes32 structHash = keccak256(abi.encode(hook.RELEASE_TYPEHASH(), id, who, hook.nonces(who), deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", hook.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    // ---------------- guardian pause ----------------

    function test_pause_blocksNewDeposits() public {
        vm.prank(guardian);
        hook.setPaused(true);
        vm.prank(tenant);
        vm.expectRevert(DepositLockHook.Paused.selector);
        hook.deposit(DEPOSIT, landlord, tenancyEnd);
    }

    function test_pause_stopsJitButSwapsStillWork() public {
        uint256 id = _deposit(tenant);
        vm.prank(guardian);
        hook.setPaused(true);
        uint256 before = hook.valueOf(id);
        swap(key, true, -10e18, ZERO_BYTES);
        swap(key, false, -10e18, ZERO_BYTES);
        assertEq(hook.valueOf(id), before, "paused vault must not provide liquidity");
    }

    function test_pause_neverBlocksRelease() public {
        uint256 id = _deposit(tenant);
        vm.prank(guardian);
        hook.setPaused(true);
        vm.prank(tenant);
        hook.approveRelease(id);
        vm.prank(landlord);
        hook.approveRelease(id);
        assertFalse(hook.isLocked(id), "release must work while paused");
    }

    function test_onlyGuardianCanPause() public {
        vm.prank(stranger);
        vm.expectRevert(DepositLockHook.NotGuardian.selector);
        hook.setPaused(true);
    }

    function test_guardianTransfer_isTwoStep() public {
        address next = makeAddr("nextGuardian");
        vm.prank(guardian);
        hook.transferGuardian(next);
        assertEq(hook.guardian(), guardian, "not transferred until accepted");
        vm.prank(stranger);
        vm.expectRevert(DepositLockHook.NotGuardian.selector);
        hook.acceptGuardian();
        vm.prank(next);
        hook.acceptGuardian();
        assertEq(hook.guardian(), next);
    }

    // ---------------- signed approvals ----------------

    function test_signedApprovals_releaseWhenRelayed() public {
        uint256 id = _signerTenancy();
        uint256 deadline = block.timestamp + 1 days;
        bytes memory tSig = _sign(TENANT_PK, id, deadline);
        bytes memory lSig = _sign(LANDLORD_PK, id, deadline);
        // A letting agent (or anyone) relays both signatures; neither party sends a transaction.
        vm.startPrank(stranger);
        hook.approveReleaseWithSig(id, signerTenant, deadline, tSig);
        assertTrue(hook.isLocked(id), "one signature must not release");
        hook.approveReleaseWithSig(id, signerLandlord, deadline, lSig);
        vm.stopPrank();
        assertFalse(hook.isLocked(id));
    }

    function test_signedApproval_cannotBeReplayed() public {
        uint256 id = _signerTenancy();
        uint256 deadline = block.timestamp + 1 days;
        bytes memory tSig = _sign(TENANT_PK, id, deadline);
        hook.approveReleaseWithSig(id, signerTenant, deadline, tSig);
        vm.expectRevert(DepositLockHook.InvalidSigner.selector);
        hook.approveReleaseWithSig(id, signerTenant, deadline, tSig);
    }

    function test_signedApproval_expires() public {
        uint256 id = _signerTenancy();
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory tSig = _sign(TENANT_PK, id, deadline);
        vm.warp(deadline + 1);
        vm.expectRevert(DepositLockHook.SignatureExpired.selector);
        hook.approveReleaseWithSig(id, signerTenant, deadline, tSig);
    }

    function test_signedApproval_wrongSignerRejected() public {
        uint256 id = _signerTenancy();
        uint256 deadline = block.timestamp + 1 days;
        bytes memory lSig = _sign(LANDLORD_PK, id, deadline);
        // Landlord's signature presented as the tenant's.
        vm.expectRevert(DepositLockHook.InvalidSigner.selector);
        hook.approveReleaseWithSig(id, signerTenant, deadline, lSig);
    }

    function test_signedApproval_strangerSignatureRejected() public {
        uint256 id = _signerTenancy();
        uint256 deadline = block.timestamp + 1 days;
        uint256 strangerPk = 0xBAD;
        bytes memory sig = _sign(strangerPk, id, deadline);
        vm.expectRevert(DepositLockHook.NotParty.selector);
        hook.approveReleaseWithSig(id, vm.addr(strangerPk), deadline, sig);
    }

    function test_signedApproval_malleatedSignatureRejected() public {
        uint256 id = _signerTenancy();
        uint256 deadline = block.timestamp + 1 days;
        bytes memory sig = _sign(TENANT_PK, id, deadline);
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(sig, 32))
            s := mload(add(sig, 64))
            v := byte(0, mload(add(sig, 96)))
        }
        // Same signature, flipped to the high-s twin: valid maths, but must be refused.
        bytes memory flipped = abi.encodePacked(r, bytes32(N - uint256(s)), v == 27 ? uint8(28) : uint8(27));
        vm.expectRevert(abi.encodeWithSelector(ECDSA.ECDSAInvalidSignatureS.selector, bytes32(N - uint256(s))));
        hook.approveReleaseWithSig(id, signerTenant, deadline, flipped);
    }
}
