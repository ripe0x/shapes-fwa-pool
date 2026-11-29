// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {ForkBase, IFwaAdmin, IOwnable} from "./ForkBase.sol";
import {managerParams} from "./ForkManager.t.sol";
import {TestVaultOps, ANY_DESIGN} from "../utils/TestVaultOps.sol";
import {DeployCore} from "../../script/DeployCore.sol";
import {PackManager} from "../../src/PackManager.sol";
import {PackManagerFactory} from "../../src/PackManagerFactory.sol";
import {VaultLib} from "../../src/VaultLib.sol";
import {
    IShapes, IShapePacks, IFWAV2, IERC721Min, IFloorOracle, LISTING_ALLOCATED
} from "../../src/interfaces/External.sol";

interface IFwaPurchaser {
    function acceptDepositorBid(uint256 listingId) external;
    function keepNFT(uint256 listingId) external;
    function setCollectionsWhitelisted(address[] calldata collections, bool allowed) external;
    function processAcquisitions(uint256 maxCount) external returns (uint256 processed);
}

/// @notice Plain-backing rules on a real personal manager from the real factory flow: a keeper
///         lists at exactly the configured target (duplicates allowed), the owner chooses any
///         backing between the keep floor and FWA's oracle cap, and FWA's push lands in an empty
///         receive() far inside the 100,000 gas stipend. Nothing is mocked.
contract ForkPlainBackingTest is ForkBase {
    PackManagerFactory factory;

    receive() external payable {}

    function setUp() public override {
        super.setUp();
        factory = DeployCore.deployFactory(FWA, SHAPES, PACKS);
    }

    function _create(address who, uint256 funding) internal returns (PackManager m) {
        bytes32 h = TestVaultOps.factoryHash(factory, managerParams());
        vm.prank(who);
        m = factory.create{value: funding}(who, managerParams(), ANY_DESIGN, h);
    }

    function _build(PackManager m, address who, uint256[] memory proposals) internal returns (uint256) {
        bytes32 h = TestVaultOps.configurationHash(m);
        vm.prank(who);
        return m.build(UNITS, proposals, 0, h);
    }

    function _one(uint256 v) internal pure returns (uint256[] memory a) {
        a = new uint256[](1);
        a[0] = v;
    }

    /// @dev The keep floor FWA marks every allocation against: value + ceil(value / 19).
    function _floor(uint256 units) internal pure returns (uint256) {
        uint256 value = units * 0.01 ether;
        return value + value / 19 + (value % 19 == 0 ? 0 : 1);
    }

    // ------------------------------------------------------------------ keeper lists at the target

    /// @dev (a) A keeper builds several same-size packs at the identical target backing in one call,
    ///      and a later build at that same backing lists too: backings are no longer unique.
    function test_keeperBuildsManyAtOneTargetAndTheyShare() public {
        PackManager m = _create(alice, 4 ether);
        (, uint256 target,) = m.edge(UNITS);
        assertGt(target, 0);

        uint256[] memory three = new uint256[](3);
        three[0] = target;
        three[1] = target;
        three[2] = target;
        _build(m, keeper, three);
        assertEq(m.openListingCount(), 3, "three same-backing packs all list");

        _build(m, keeper, _one(target));
        assertEq(m.openListingCount(), 4, "a fourth at the same backing lists too");

        for (uint256 i; i < 4; ++i) {
            assertEq(m.position(m.openListingAt(i)).backing, target, "every listing carries the shared target");
        }
    }

    /// @dev (b) A non-owner that proposes anything other than the exact target is refused.
    function test_nonOwnerOffTargetReverts() public {
        PackManager m = _create(alice, 2 ether);
        (, uint256 target,) = m.edge(UNITS);

        bytes32 h = TestVaultOps.configurationHash(m);
        vm.prank(keeper);
        vm.expectRevert(VaultLib.InvalidBacking.selector);
        m.build(UNITS, _one(target + 10_000), 0, h);

        h = TestVaultOps.configurationHash(m);
        vm.prank(keeper);
        vm.expectRevert(VaultLib.InvalidBacking.selector);
        m.build(UNITS, _one(target - 10_000), 0, h);

        assertEq(m.openListingCount(), 0, "no listing opened at an off-target backing");
    }

    // ------------------------------------------------------------------ owner chooses the backing

    /// @dev (c) The owner lists above and below the target (while above the floor); below the floor
    ///      is refused.
    function test_ownerChoosesWithinFloor() public {
        PackManager m = _create(alice, 6 ether); // alice is both owner and funder
        (, uint256 target,) = m.edge(UNITS);
        uint256 floor = _floor(UNITS);
        assertGt(target, floor, "target sits above the keep floor");

        // Above the target.
        uint256 high = target + 0.01 ether;
        _build(m, alice, _one(high));
        assertEq(m.position(m.openListingAt(0)).backing, high, "owner lists above target");

        // Below the target but above the floor.
        uint256 low = floor + 0.001 ether;
        assertLt(low, target);
        _build(m, alice, _one(low));
        assertEq(m.position(m.openListingAt(1)).backing, low, "owner lists below target, above floor");

        // Below the floor: refused.
        bytes32 h = TestVaultOps.configurationHash(m);
        vm.prank(alice);
        vm.expectRevert(VaultLib.InvalidBacking.selector);
        m.build(UNITS, _one(floor - 10_000), 0, h);
        assertEq(m.openListingCount(), 2, "sub-floor build opened nothing");
    }

    /// @dev (c) Above FWA's oracle cap the owner is refused. The cap is live only while the floor
    ///      exemption is lifted, so lift it and read the real cap from the oracle.
    function test_ownerAboveOracleCapReverts() public {
        PackManager m = _create(alice, 6 ether);

        vm.prank(IOwnable(address(FWA)).owner());
        IFwaAdmin(address(FWA)).setOracleExemptCollection(address(PACKS), false);
        setPackAsk(0.1 ether); // a cap comfortably above the 6-unit floor and target
        // Let the fresh oracle quote mature past FWA's challenge period, then stay in an open window.
        vm.warp(block.timestamp + 7 hours);
        vm.roll(block.number + 7 * 300);
        toOpen();

        (, uint256 ask,,) = IFloorOracle(FWA.floorOracle()).getFloorRange(address(PACKS));
        uint256 cap = ask * (10_000 + FWA.oracleCeilingPremiumBps()) / 10_000;
        (, uint256 target, bool ok) = m.edge(UNITS);
        assertTrue(ok && target <= cap, "target still admissible under the live cap");

        bytes32 h = TestVaultOps.configurationHash(m);
        vm.prank(alice);
        vm.expectRevert(VaultLib.InvalidBacking.selector);
        m.build(UNITS, _one(cap + 1), 0, h);
        assertEq(m.openListingCount(), 0, "above the cap opened nothing");

        // At the cap the owner still lists (profitable, within the floor/cap band).
        _build(m, alice, _one(cap));
        assertEq(m.position(m.openListingAt(0)).backing, cap, "owner lists right at the cap");
    }

    // ------------------------------------------------------------------ FWA's push into receive()

    /// @dev (e) FWA pushes settlement and kick ETH into the clone's receive() with a 100,000 gas
    ///      stipend. receive() now only accepts ETH, so the push costs a tiny constant.
    function test_receiveStaysFarInsideTheStipend() public {
        PackManager m = _create(alice, 1 ether);
        vm.cool(address(m)); // a real push hits a cold account
        uint256 g = gasleft();
        (bool okCall,) = payable(address(m)).call{value: 1 wei}("");
        uint256 used = g - gasleft();
        assertTrue(okCall, "receive() accepts the push");
        emit log_named_uint("manager receive() gas (incl. call overhead), cold", used);
        assertLt(used, 100_000, "far inside FWA's 100,000 gas push stipend");
    }
}

/// @notice Keep and bid outcomes on a personal manager, driven by FWA's real randomness. Forks
///         right before a historical acquisition request whose real VRF word selects listing #22
///         of 30 posted at exactly 64,896,174,863,380,000 wei backing (sim/find_selection.py), then
///         replays the real request and fulfillment calls. Only the purchaser's choice is ours.
/// @dev    Settles the disputed economics of a bid by measuring every wei. Also confirms the new
///         `Picked(listingId, kept)` event carries the correct flag for each outcome.
contract ForkPlainBackingSelectionTest is Test {
    IShapes constant SHAPES = IShapes(0x6fE9193276bF7aBCbEE44AB7aFd717d637D6FAf0);
    IShapePacks constant PACKS = IShapePacks(0xf21514B090Da7dF4390803497d6ae673801E5cA7);
    IFWAV2 constant FWA = IFWAV2(0x958C41181182e76F221331b2755b77D9e1426A98);
    bytes32 constant REQUEST_TX = 0x3c030ce52b8ef58a5c499b9c6e6d02e4233ae670bcb25c7667fe20404e493f36;
    uint256 constant REQUEST_BLOCK = 26_310_897;
    uint256 constant INDEX = 7;
    uint256 constant SLOT = 277;
    address constant PURCHASER = 0x88d0e89E7f502Aa49a564b683e19089c771776c3;
    uint256 constant BACKING = 64_800_000_000_000_000;
    uint256 constant P = 0.06 ether;
    bytes32 constant PICKED = keccak256("Picked(uint256,bool)");

    PackManagerFactory factory;
    PackManager m;
    uint256 selected;
    address owner = makeAddr("pack-vault-test-manager-owner");
    address keeper = makeAddr("pack-vault-test-manager-keeper");

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }

    receive() external payable {}

    function _assertPicked(uint256 id, bool kept) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(m) || logs[i].topics.length < 2 || logs[i].topics[0] != PICKED) continue;
            assertEq(uint256(logs[i].topics[1]), id, "Picked listingId");
            assertEq(abi.decode(logs[i].data, (bool)), kept, "Picked kept flag");
            found = true;
        }
        assertTrue(found, "settlement emitted Picked");
    }

    function _select() internal {
        vm.createSelectFork("mainnet", REQUEST_TX);
        assertEq(FWA.unsettledAcquisitionCount(), 0, "queue empty before the request");
        assertEq(owner.code.length + owner.balance + keeper.code.length + keeper.balance, 0, "clean actors");
        // Before ShapePacks' admission: FWA's owner makes the real admission and exemption calls.
        address[] memory cols = new address[](1);
        cols[0] = address(PACKS);
        vm.startPrank(IOwnable(address(FWA)).owner());
        IFwaPurchaser(address(FWA)).setCollectionsWhitelisted(cols, true);
        IFwaAdmin(address(FWA)).setOracleExemptCollection(address(PACKS), true);
        vm.stopPrank();
        vm.fee(0.15 gwei);
        vm.txGasPrice(0.2 gwei);

        factory = DeployCore.deployFactory(FWA, SHAPES, PACKS);
        vm.deal(owner, 5 ether);
        vm.deal(keeper, 1 ether);
        VaultLib.Params memory replayParams = managerParams();
        replayParams.backingRatioBps = 10_800;
        replayParams.gasCeiling = 0.15 gwei;
        replayParams.maxTip = 0;
        bytes32 _expectedCreate = TestVaultOps.factoryHash(factory, replayParams);
        vm.prank(owner);
        m = factory.create{value: 2 ether}(owner, replayParams, ANY_DESIGN, _expectedCreate);
        (, uint256 target, bool ok) = m.edge(6);
        assertTrue(ok);
        assertEq(target, BACKING, "exact backing the replayed word was found for");
        Filler filler = new Filler{value: 3 ether}(FWA, PACKS, SHAPES);
        for (uint256 i; i < 30; ++i) {
            if (i == INDEX) {
                bytes32 _expectedBuild = TestVaultOps.configurationHash(m);
                vm.prank(keeper);
                m.build(6, _oneC(BACKING), 0, _expectedBuild);
                selected = m.openListingAt(0);
            } else {
                filler.createAndList(BACKING);
            }
        }
        bytes32 restored = m.configurationHash();
        vm.prank(owner);
        m.setParams(managerParams(), restored);
        (,,,,,,,, uint256 slot,,) = FWA.listings(selected);
        assertEq(slot, SLOT, "slot prediction");
        string memory key = string.concat(".", vm.toString(REQUEST_BLOCK));
        string memory fx = vm.readFile("test/fixtures/selection.json");
        _call(fx, key, "req");
        vm.roll(vm.parseJsonUint(fx, string.concat(key, ".fulBlock")));
        vm.warp(vm.parseJsonUint(fx, string.concat(key, ".fulTimestamp")));
        vm.setBlockhash(REQUEST_BLOCK, vm.parseJsonBytes32(fx, string.concat(key, ".reqBlockHash")));
        vm.fee(vm.parseJsonUint(fx, string.concat(key, ".fulBaseFee")));
        _call(fx, key, "ful");
        (,, address purchaser,,,,,,,, uint8 status) = FWA.listings(selected);
        assertEq(status, LISTING_ALLOCATED, "the real word selected the manager's listing");
        assertEq(purchaser, PURCHASER);
        vm.fee(0.15 gwei);
        vm.txGasPrice(0.2 gwei);
    }

    function _call(string memory fx, string memory key, string memory leg) internal {
        address from = vm.parseJsonAddress(fx, string.concat(key, ".", leg, "From"));
        address to = vm.parseJsonAddress(fx, string.concat(key, ".", leg, "To"));
        bytes memory input = vm.parseJsonBytes(fx, string.concat(key, ".", leg, "Input"));
        uint256 value = keccak256(bytes(leg)) == keccak256("req") ? vm.parseJsonUint(fx, string.concat(key, ".reqValue")) : 0;
        vm.txGasPrice(vm.parseJsonUint(fx, string.concat(key, ".", leg, "GasPrice")));
        vm.deal(address(this), address(this).balance + value);
        vm.prank(from, from);
        (bool ok, bytes memory ret) = to.call{value: value}(input);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    /// @dev Let FWA's other historical requests expire and process, so new listings may activate.
    function _drain() internal {
        vm.warp(block.timestamp + 25 hours);
        vm.roll(block.number + 7_500);
        IFwaPurchaser(address(FWA)).processAcquisitions(50);
        assertEq(FWA.unsettledAcquisitionCount(), 0);
    }

    function _oneC(uint256 v) internal pure returns (uint256[] memory a) {
        a = new uint256[](1);
        a[0] = v;
    }

    /// @dev (d) Keep: the purchaser keeps the pack and FWA pushes B (1 - s) into the clone's empty
    ///      receive(); sync classifies it a keep and emits Picked(kept=true). A replacement build
    ///      pays two fresh mints.
    function test_keep_emitsPickedKeptAndPaysExactBacking() public {
        _select();
        (,,, uint256 packId,,,,,,,) = FWA.listings(selected);
        uint256 before = address(m).balance;
        // Everything the receive path touches starts cold, as in a real transaction.
        vm.cool(address(m));
        vm.cool(address(factory.implementation()));
        vm.cool(address(PACKS));
        vm.prank(PURCHASER);
        IFwaPurchaser(address(FWA)).keepNFT(selected);
        uint256 keepPay = BACKING * 9_900 / 10_000;
        assertEq(address(m).balance - before, keepPay, "backing less the 1% settlement fee");
        assertEq(PACKS.ownerOf(packId), PURCHASER, "the purchaser keeps the pack");
        emit log_named_uint("KEEP: manager receives into receive() (wei)", keepPay);

        vm.recordLogs();
        bytes32 _expectedSync = TestVaultOps.configurationHash(m);
        vm.prank(keeper);
        uint256 syncPay = m.sync(_oneC(selected), 0, 0, _expectedSync);
        _assertPicked(selected, true);
        assertGt(syncPay, 0, "resolving the selection is paid");
        assertEq(m.openListingCount(), 0);
        (uint256 tracked,,,,,) = m.totals();
        assertEq(tracked, 0, "the kept pack left the book");

        // Replacement: fresh paid primary mints, not a remint of anything returned.
        _drain();
        uint256 supply = SHAPES.totalSupply();
        uint256 bal = address(m).balance;
        (, uint256 target,) = m.edge(6);
        bytes32 _expectedBuild = TestVaultOps.configurationHash(m);
        vm.prank(keeper);
        uint256 pay = m.build(6, _oneC(target), 0, _expectedBuild);
        assertEq(SHAPES.totalSupply() - supply, 2, "two new Shapes");
        assertEq(bal - address(m).balance, P + 0.002 ether + target + pay, "exact replacement cost");
    }

    /// @dev (d) Bid: the purchaser takes the depositor's bid. The pack returns and relists with no
    ///      new mint; sync emits Picked(kept=false). This records exactly where the backing went:
    ///      the manager does NOT net +B(k-1); it forfeits the whole posted backing and keeps only
    ///      the returned pack.
    function test_bid_emitsPickedNotKeptAndForfeitsBacking() public {
        _select();
        (,,, uint256 packId,,,,,,,) = FWA.listings(selected);
        uint256 p0 = PURCHASER.balance;
        uint256 mBeforeSettle = address(m).balance;
        uint256 creditBefore = FWA.feeCredit(address(m));

        vm.prank(PURCHASER);
        IFwaPurchaser(address(FWA)).acceptDepositorBid(selected);
        uint256 purchaserGot = BACKING * 9_000 / 10_000;
        assertEq(PURCHASER.balance - p0, purchaserGot, "purchaser gets 90% of the backing");
        assertEq(address(m).balance, mBeforeSettle, "the bid pushes no ETH to the manager");
        assertEq(PACKS.ownerOf(packId), address(m), "the pack returns to the manager");

        uint256 creditBeforeSync = FWA.feeCredit(address(m));
        vm.recordLogs();
        bytes32 _expectedSync = TestVaultOps.configurationHash(m);
        vm.prank(keeper);
        uint256 syncPay = m.sync(_oneC(selected), 0, 0, _expectedSync);
        _assertPicked(selected, false);
        assertEq(m.idlePackCount(), 1, "pack back in inventory");

        // Absolute accounting of the bid outcome (settles the disputed claim). The backing never
        // returns to the manager: the purchaser took 90%, FWA retained 10%, and the manager keeps
        // only the returned pack (0.06 ETH face). The manager's balance moves over the resolution
        // only by the fee credit the sync sweeps in, minus the keeper's pay — NOT by any backing.
        uint256 creditSwept = creditBeforeSync - FWA.feeCredit(address(m));
        emit log_named_uint("BID: backing posted by manager (wei)", BACKING);
        emit log_named_uint("BID: purchaser received (wei)", purchaserGot);
        emit log_named_uint("BID: FWA retained of backing (wei)", BACKING - purchaserGot);
        emit log_named_uint("BID: manager balance before settle (wei)", mBeforeSettle);
        emit log_named_uint("BID: manager balance after sync (wei)", address(m).balance);
        emit log_named_uint("BID: fee credit swept into manager at sync (wei)", creditSwept);
        emit log_named_uint("BID: keeper sync pay (wei)", syncPay);
        // Balance delta is exactly (fee credit swept - keeper pay); the backing is gone.
        assertEq(address(m).balance, mBeforeSettle + creditSwept - syncPay, "only swept fees move cash, never the backing");
        creditBefore; // retained for reference; the sweep is measured against the pre-sync credit

        _drain();
        uint256 supply = SHAPES.totalSupply();
        (, uint256 target,) = m.edge(6);
        bytes32 _expectedList = TestVaultOps.configurationHash(m);
        vm.prank(keeper);
        m.list(_oneC(target), 0, _expectedList);
        assertEq(SHAPES.totalSupply(), supply, "reuse mints nothing");
        assertEq(m.openListingCount(), 1);
        assertEq(m.idlePackCount(), 0);
    }

    /// @dev Removal while a listing is allocated: the real settlement still completes and syncs,
    ///      the returned pack cannot relist, and the owner still takes it out.
    function test_dewhitelistedDuringSelectionStillSettles() public {
        _select();
        address[] memory cols = new address[](1);
        cols[0] = address(PACKS);
        vm.prank(IOwnable(address(FWA)).owner());
        IFwaPurchaser(address(FWA)).setCollectionsWhitelisted(cols, false);
        assertFalse(FWA.canDeposit(address(PACKS)));
        (,,, uint256 packId,,,,,,,) = FWA.listings(selected);
        vm.prank(PURCHASER);
        IFwaPurchaser(address(FWA)).acceptDepositorBid(selected);
        bytes32 h = m.configurationHash();
        vm.prank(keeper);
        m.sync(_oneC(selected), 0, 0, h);
        assertEq(m.openListingCount(), 0);
        assertEq(m.idlePackCount(), 1, "pack back in inventory");
        (,, bool admitted) = m.edge(6);
        assertFalse(admitted, "no relist after removal");
        vm.prank(owner);
        m.withdrawPacks(owner, 1);
        assertEq(PACKS.ownerOf(packId), owner, "owner recovers the pack");
        uint256 cash = address(m).balance;
        vm.prank(owner);
        m.withdraw(owner, cash);
        (uint256 tracked, uint256 idle,,,,) = m.totals();
        assertEq(tracked + idle + address(m).balance, 0, "empty book, empty balance");
    }

    /// @dev A silent purchaser: after the settlement window the manager reclaims B (1 - s), which
    ///      beats keeping its 0.06 pack, and the purchaser receives the pack.
    function test_silentPurchaser_reclaimsBacking() public {
        _select();
        bytes32 _expectedApply = TestVaultOps.configurationHash(m);
        vm.prank(keeper);
        m.sync(new uint256[](0), 0, 0, _expectedApply); // applies the selection (paid), resolves nothing yet
        bytes32 _expectedEarly = TestVaultOps.configurationHash(m);
        vm.prank(keeper);
        vm.expectRevert(VaultLib.Nothing.selector);
        m.sync(_oneC(selected), 0, 0, _expectedEarly); // the purchaser's window is still open
        vm.warp(block.timestamp + FWA.settlementWindow());
        uint256 before = address(m).balance;
        uint256 k0 = keeper.balance;
        bytes32 _expectedResolve = TestVaultOps.configurationHash(m);
        vm.prank(keeper);
        m.sync(_oneC(selected), 0, 0, _expectedResolve);
        assertEq(address(m).balance - before + (keeper.balance - k0), BACKING * 9_900 / 10_000);
        assertEq(m.openListingCount(), 0);
    }
}

contract Filler {
    IFWAV2 private immutable fwa;
    IShapePacks private immutable packs;
    IShapes private immutable shapes;

    constructor(IFWAV2 f, IShapePacks p, IShapes s) payable {
        (fwa, packs, shapes) = (f, p, s);
        IERC721Min(address(p)).setApprovalForAll(address(f), true);
    }

    function createAndList(uint256 backing) external returns (uint256) {
        uint32[] memory counts = new uint32[](9);
        counts[0] = 3;
        uint256 pack = packs.createPack{value: 0.03 ether + 3 * shapes.mintFee()}(new uint256[](0), counts);
        return fwa.listNFT{value: backing}(address(packs), pack);
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }
}
