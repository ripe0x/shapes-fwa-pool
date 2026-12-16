// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, console2} from "forge-std/Test.sol";
import {PackManager} from "../../src/PackManager.sol";
import {IFWAV2, IShapes, IShapePacks} from "../../src/interfaces/External.sol";

interface IFees {
    function pendingFees(uint256 listingId) external view returns (uint256);
}

/// @notice Harvest gas at batch sizes above 16, on a real v2 manager with real FWA fee state. The candidate
///         implementation (VaultLib.MAX_HARVEST_BATCH) is etched over the live implementation, so the clone keeps
///         its own storage; only the code it delegates to changes. Each test is one transaction from a cold start.
contract ForkHarvestScaleTest is Test {
    address constant MANAGER = 0x4316F36F6081c10Da1Cb4ECb7bEE82997D326084;
    address constant IMPL = 0x92a79bCBAb6fC6121bc586D4Daee12F4d7eB2118;
    address constant FWA = 0x958C41181182e76F221331b2755b77D9e1426A98;
    address caller;
    uint256[] ids;

    function setUp() public {
        vm.createSelectFork(vm.envOr("FORK_RPC", string("https://mainnet.gateway.tenderly.co")), 26644020);
        caller = makeAddr("pack-vault-test-harvest-caller");
        assertEq(caller.code.length, 0);
        assertEq(caller.balance, 0);
        PackManager live = PackManager(payable(MANAGER));
        PackManager cand = new PackManager(IFWAV2(address(live.fwa())), IShapes(address(live.shapes())),
            IShapePacks(address(live.packs())), live.factory());
        vm.etch(IMPL, address(cand).code);
        uint256 n = live.openListingCount();
        uint256[] memory all = new uint256[](n);
        uint256 k;
        for (uint256 i; i < n; ++i) {
            uint256 id = live.openListingAt(i);
            if (IFees(FWA).pendingFees(id) != 0) all[k++] = id;
        }
        // ascending
        for (uint256 i = 1; i < k; ++i) {
            uint256 v = all[i];
            uint256 j = i;
            while (j > 0 && all[j - 1] > v) { all[j] = all[j - 1]; --j; }
            all[j] = v;
        }
        for (uint256 i; i < k; ++i) ids.push(all[i]);
        console2.log("open listings", n, "with fees", k);
    }

    function _first(uint256 n) internal view returns (uint256[] memory out) {
        if (n > ids.length) n = ids.length;
        out = new uint256[](n);
        for (uint256 i; i < n; ++i) out[i] = ids[i];
    }

    function _harvest(uint256 n) internal returns (uint256) {
        uint256[] memory b = _first(n);
        vm.cool(MANAGER);
        vm.cool(IMPL);
        vm.cool(FWA);
        vm.prank(caller);
        uint256 g = gasleft();
        PackManager(payable(MANAGER)).harvest(b, 0);
        g -= gasleft();
        console2.log("harvest listings", b.length, "gas", g);
        return g;
    }

    function _fwaOnly(uint256 n) internal {
        uint256[] memory b = _first(n);
        vm.cool(MANAGER);
        vm.cool(FWA);
        vm.prank(MANAGER);
        uint256 g = gasleft();
        IFWAV2(FWA).claimListingFees(b);
        g -= gasleft();
        console2.log("fwa claim only listings", b.length, "gas", g);
    }

    function test_harvest16() public { _harvest(16); }
    function test_harvest32() public { _harvest(32); }
    function test_harvest64() public { _harvest(64); }
    function test_harvestAll() public { _harvest(type(uint256).max); }

    /// The bound itself: a full 200-listing harvest stays under 16,777,216 / 1.5 (a wallet's estimate pad),
    /// and 201 is refused. Needs a manager with at least 201 listings holding fees (0x4316...6084 had 205).
    function test_harvestAtBoundFitsWithWalletPad() public {
        vm.skip(ids.length < 201);
        uint256 g = _harvest(200);
        assertLt(g, uint256(16_777_216) * 2 / 3);
        uint256[] memory b = _first(201);
        vm.expectRevert();
        PackManager(payable(MANAGER)).harvest(b, 0);
    }
    function test_fwa16() public { _fwaOnly(16); }
    function test_fwaAll() public { _fwaOnly(type(uint256).max); }
}
