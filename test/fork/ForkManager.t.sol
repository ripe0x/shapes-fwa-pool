// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {Ownable} from "solady/auth/Ownable.sol";
import {ForkBase, IFwaAdmin, IOwnable, IOracleAdmin} from "./ForkBase.sol";
import {TestVaultOps, ANY_DESIGN} from "../utils/TestVaultOps.sol";
import {DeployCore} from "../../script/DeployCore.sol";
import {PackManager} from "../../src/PackManager.sol";
import {PackManagerFactory} from "../../src/PackManagerFactory.sol";
import {PackAccount} from "../../src/PackAccount.sol";
import {StrategyLib} from "../../src/StrategyLib.sol";
import {VaultLib} from "../../src/VaultLib.sol";
import {
    IShapes, IShapePacks, IFWAV2, IERC721Min, LISTING_ACTIVE, LISTING_ALLOCATED, LISTING_WITHDRAWN
} from "../../src/interfaces/External.sol";

interface IApproval {
    function isApprovedForAll(address owner, address operator) external view returns (bool);
}

interface IFwaPurchaser {
    function acceptDepositorBid(uint256 listingId) external;
    function keepNFT(uint256 listingId) external;
    function setCollectionsWhitelisted(address[] calldata collections, bool allowed) external;
    function processAcquisitions(uint256 maxCount) external returns (uint256 processed);
}

/// @dev Parameters a personal manager runs with in these tests: the canary's gas ceilings and
///      work fee, both budgets enabled so exit work is paid from the manager's own ETH.
function managerParams() pure returns (VaultLib.Params memory p) {
        p.gasSchedule = VaultLib.defaultGasSchedule();
        p.backingRatioBps = 12_000;
        p.acceptedMintFee = 0.001 ether;
        p.minDeposit = 0.01 ether;
        p.minDistribution = 0.01 ether;
    p.minEdgeBps = 100;
    p.keeperShareBps = 2_500;
    p.packUnitsMask = uint64(1) << 6;
    p.gasCeiling = 0.5 gwei;
    p.essentialCeiling = 0.5 gwei;
    p.maxTip = 0.05 gwei;
    p.workFee = 0.00002 ether;
    p.reserve = 0.005 ether;
    p.routineCap = 0.03 ether;
    p.routineRate = 0.01 ether;


}

/// @notice Personal managers on the real FWA, Shapes and ShapePacks at the pinned block, beside the
///         pooled vault ForkBase deploys. Nothing is mocked; other parties act through their real
///         entry points (FWA's owner, the oracle owner, a keeper, the managers' owners).
contract ForkManagerTest is ForkBase {
    PackManagerFactory factory;
    address carol = makeAddr("pack-vault-test-carol");

    receive() external payable {} // this contract also calls paid work directly

    function setUp() public override {
        super.setUp();
        assertEq(carol.code.length, 0, "test actor has code on mainnet");
        assertEq(carol.balance, 0, "test actor has mainnet balance");
        factory = DeployCore.deployFactory(FWA, SHAPES, PACKS);
        vm.deal(carol, 50 ether);
    }

    function _create(address who, uint256 funding) internal returns (PackManager m) {
        bytes32 _expected19 = TestVaultOps.factoryHash(factory, managerParams());
        vm.prank(who);
        m = factory.create{value: funding}(who, managerParams(), ANY_DESIGN, _expected19);
    }

    function _build(PackAccount a, uint256 n) internal returns (uint256 pay) {
        vm.prank(keeper);
        pay = TestVaultOps.restock(a, n, UNITS, 0);
    }

    function _sumBacking(PackAccount a) internal view returns (uint256 sum) {
        for (uint256 i; i < a.openListingCount(); ++i) sum += a.position(a.openListingAt(i)).backing;
    }

    // ------------------------------------------------------------------ factory

    /// @dev An owner that could never act (the factory, or the manager itself) would lock the funds.
    function test_createRejectsOwnersThatCannotAct() public {
        address predicted = vm.computeCreateAddress(address(factory), vm.getNonce(address(factory)));
        bytes32 _expected20 = TestVaultOps.factoryHash(factory, managerParams());
        vm.prank(alice);
        vm.expectRevert(Ownable.Unauthorized.selector);
        factory.create{value: 1 ether}(address(factory), managerParams(), ANY_DESIGN, _expected20);
        bytes32 _expected21 = TestVaultOps.factoryHash(factory, managerParams());
        vm.prank(alice);
        vm.expectRevert(Ownable.Unauthorized.selector);
        factory.create{value: 1 ether}(predicted, managerParams(), ANY_DESIGN, _expected21);
    }

    function test_createInitializesAtomically() public {
        address predicted = vm.computeCreateAddress(address(factory), vm.getNonce(address(factory)));
        uint256 dust = predicted.balance; // a fresh address can still hold mainnet dust
        uint256 factoryDust = address(factory).balance;
        uint256 g = gasleft();
        PackManager m = _create(alice, 1 ether);
        emit log_named_uint("gas factory.create (clone + initialize)", g - gasleft());
        assertEq(address(m), predicted);
        assertEq(address(m).code.length, 44, "ERC-1167 minimal proxy (PUSH0 form)");
        assertEq(m.owner(), alice);
        assertEq(address(m).balance, 1 ether + dust, "funding forwarded in the same call");
        assertEq(address(factory).balance, factoryDust, "creation retains none of the supplied funding");
        assertEq(factory.managerCount(), 1);
        assertEq(factory.managerAt(0), address(m));
        assertTrue(factory.isManager(address(m)));
        assertEq(keccak256(abi.encode(m.getParams())), keccak256(abi.encode(managerParams())));

        assertEq(m.budget(), managerParams().routineCap);
        assertEq(m.deploymentBlock(), block.number);
        assertEq(m.acquisitionCursor(), FWA.nextSequenceToProcess());
        assertTrue(IApproval(address(PACKS)).isApprovedForAll(address(m), address(FWA)), "FWA may take listed packs");
        assertEq(address(m.fwa()), address(FWA));
        assertEq(m.factory(), address(factory));
        assertFalse(m.listingPaused());
        assertFalse(m.windingDown());
        // The implementation never gets an owner.
        assertEq(PackManager(payable(factory.implementation())).owner(), address(0));
    }

    /// @dev Deployment gas of the shared contracts (libraries are deployed by the test harness and
    ///      estimated from their size in docs/UNIFIED-SYSTEM.md).
    function test_deploymentGas() public {
        uint256 g = gasleft();


        g = gasleft();
        DeployCore.deploy(FWA, SHAPES, PACKS, owner, defaultParams(), 0.01 ether, keccak256(abi.encode(defaultParams(), SHAPES.mintFee(), false, false)));
        emit log_named_uint("gas PackVault + postflight", g - gasleft());
        g = gasleft();
        DeployCore.deployFactory(FWA, SHAPES, PACKS);
        emit log_named_uint("gas PackManagerFactory + implementation + postflight", g - gasleft());
    }

    function test_initializeOnlyOnceOnlyByFactory() public {
        PackManager m = _create(alice, 0.1 ether);
        PackManager impl = PackManager(payable(factory.implementation()));

        VaultLib.Params memory p = managerParams();
        vm.prank(address(factory));
        vm.expectRevert(Ownable.AlreadyInitialized.selector);
        impl.initialize(bob, p, 0);
        vm.prank(address(factory));
        vm.expectRevert(Ownable.AlreadyInitialized.selector);
        m.initialize(bob, p, 0);
        vm.prank(bob);
        vm.expectRevert(Ownable.Unauthorized.selector);
        m.initialize(bob, p, 0);
        assertEq(m.owner(), alice);
    }

    /// @dev The admin may point new creations at another implementation; managers already created
    ///      keep their code, a hash reviewed against the old implementation is refused, and only an
    ///      implementation bound to this factory is accepted.
    function test_adminChangesImplementationForNewManagersOnly() public {
        assertEq(factory.admin(), address(this));
        PackManager oldM = _create(alice, 0.1 ether);
        address oldImpl = factory.implementation();
        bytes32 staleHash = TestVaultOps.factoryHash(factory, managerParams());

        PackManager foreign = new PackManager(FWA, SHAPES, PACKS, address(this)); // bound to another factory
        vm.expectRevert(PackManagerFactory.InvalidImplementation.selector);
        factory.setImplementation(address(foreign));
        vm.expectRevert(PackManagerFactory.InvalidImplementation.selector);
        factory.setImplementation(carol);

        vm.prank(alice); // anyone may deploy a replacement; only the admin may select it
        PackManager next = new PackManager(FWA, SHAPES, PACKS, address(factory));
        vm.prank(alice);
        vm.expectRevert(PackManagerFactory.Unauthorized.selector);
        factory.setImplementation(address(next));
        factory.setImplementation(address(next));
        assertEq(factory.implementation(), address(next));

        vm.prank(bob);
        vm.expectRevert(PackManagerFactory.ConfigurationChanged.selector);
        factory.create{value: 0.1 ether}(bob, managerParams(), ANY_DESIGN, staleHash);

        PackManager newM = _create(bob, 0.1 ether);
        assertEq(keccak256(address(oldM).code), keccak256(_clone(oldImpl)), "old manager keeps its code");
        assertEq(keccak256(address(newM).code), keccak256(_clone(address(next))), "new manager clones next");
        assertEq(oldM.owner(), alice);
        assertEq(newM.owner(), bob);
        assertTrue(factory.isManager(address(oldM)) && factory.isManager(address(newM)));
    }

    function test_adminTransferIsTwoStep() public {
        vm.prank(alice);
        vm.expectRevert(PackManagerFactory.Unauthorized.selector);
        factory.transferAdmin(alice);
        factory.transferAdmin(alice);
        assertEq(factory.admin(), address(this), "pending until accepted");
        vm.prank(bob);
        vm.expectRevert(PackManagerFactory.Unauthorized.selector);
        factory.acceptAdmin();
        vm.prank(alice);
        factory.acceptAdmin();
        assertEq(factory.admin(), alice);
        assertEq(factory.pendingAdmin(), address(0));
        address impl = factory.implementation();
        vm.expectRevert(PackManagerFactory.Unauthorized.selector);
        factory.setImplementation(impl);
    }

    function _clone(address impl) internal pure returns (bytes memory) {
        return abi.encodePacked(hex"3d3d3d3d363d3d37363d73", impl, hex"5af43d3d93803e602a57fd5bf3");
    }

    function test_createRejectsBadInputs() public {
        VaultLib.Params memory p = managerParams();
        p.workFee = uint64(VaultLib.MAX_WORK_FEE + 1);
        bytes32 _expected22 = TestVaultOps.factoryHash(factory, p);
        vm.prank(alice);
        vm.expectRevert(VaultLib.OutOfBounds.selector);
        factory.create(alice, p, ANY_DESIGN, _expected22);
        bytes32 _expected23 = TestVaultOps.factoryHash(factory, managerParams());
        vm.prank(alice);
        vm.expectRevert(Ownable.NewOwnerIsZeroAddress.selector);
        factory.create(address(0), managerParams(), ANY_DESIGN, _expected23);
        assertEq(factory.managerCount(), 0);
    }

    /// @dev A9.5: every manager has an exact owner mix. Zero (no count limit) is refused at
    ///      creation and by `setDesign`, so no caller can build past what the owner chose.
    function test_zeroDesignRefused() public {
        bytes32 expected = TestVaultOps.factoryHash(factory, managerParams());
        vm.prank(alice);
        vm.expectRevert(PackAccount.InvalidDesign.selector);
        factory.create{value: 1 ether}(alice, managerParams(), 0, expected);
        PackManager m = _create(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(PackAccount.InvalidDesign.selector);
        m.setDesign(0);
        assertEq(m.design(), ANY_DESIGN);
    }

    /// @dev `preview`'s configuration hash is the one `create` checks.
    function test_previewHashCreates() public {
        (,,,,, bytes32 h) = factory.preview(managerParams());
        assertEq(h, factory.configHashFor(managerParams()));
        vm.prank(alice);
        PackManager m = factory.create{value: 0.1 ether}(alice, managerParams(), ANY_DESIGN, h);
        assertEq(m.owner(), alice);
    }

    /// @dev Identical work pays the same whatever gas limit the keeper sets: measurement is
    ///      re-anchored in each library frame, so EIP-150's withheld 1/64 is never counted.
    function test_gasLimitDoesNotChangeMeasuredPay() public {
        vm.fee(0.15 gwei);
        vm.txGasPrice(0.2 gwei);
        assertEq(block.basefee, 0.15 gwei);
        assertEq(tx.gasprice, 0.2 gwei);
        VaultLib.Params memory p = managerParams();
        p.gasSchedule.build += 1_000_000; // headroom so the measured value is never clipped
        bytes32 h = TestVaultOps.factoryHash(factory, p);
        vm.prank(alice);
        PackManager m = factory.create{value: 2 ether}(alice, p, ANY_DESIGN, h);
        uint256[] memory quotes = TestVaultOps.proposals(m, 1, UNITS);
        bytes32 expected = TestVaultOps.configurationHash(m);
        uint256 snap = vm.snapshotState();
        (uint256 payLow, uint256 measuredLow, uint256 allowance) = _buildAt(m, quotes, expected, 3_000_000);
        vm.revertToState(snap);
        (uint256 payHigh, uint256 measuredHigh,) = _buildAt(m, quotes, expected, 15_000_000);
        assertGt(payLow, 0);
        assertLt(measuredLow, allowance, "unclipped, so a forwarding error would show");
        assertEq(measuredHigh, measuredLow, "measured gas independent of the gas limit");
        assertEq(payHigh, payLow, "pay independent of the gas limit");
    }

    function _buildAt(PackManager m, uint256[] memory quotes, bytes32 expected, uint256 gasLimit)
        internal returns (uint256 pay, uint256 measured, uint256 allowance)
    {
        vm.recordLogs();
        vm.prank(keeper);
        pay = m.build{gas: gasLimit}(UNITS, quotes, 0, expected);
        bytes32 topic = keccak256("KeeperWorkMeasured(uint256,uint256,uint256,uint256,bool)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) (measured, allowance) = abi.decode(logs[i].data, (uint256, uint256));
        }
        assertGt(measured, 0, "work measured");
    }

    /// The owner's pack mix caps each size's held packs; builds below it run on the real pool,
    /// builds past it revert, and only the owner can change it.
    function test_designCapsEachPackSize() public {
        VaultLib.Params memory p = managerParams();
        p.packUnitsMask = uint64(1 << 3 | 1 << 5);
        uint256 design = 2 << 24 | 1 << 40; // two 0.03 ETH packs, one 0.05 ETH pack
        bytes32 expected = TestVaultOps.factoryHash(factory, p);
        vm.prank(alice);
        PackManager m = factory.create{value: 1 ether}(alice, p, design, expected);
        assertEq(m.design(), design);

        vm.startPrank(keeper);
        TestVaultOps.restock(m, 2, 3, 0);
        TestVaultOps.restock(m, 1, 5, 0);
        assertEq(m.recipeCount(3), 2);
        assertEq(m.recipeCount(5), 1);
        assertEq(m.openListingCount(), 3, "every designed pack lists");
        uint256[] memory one = TestVaultOps.proposals(m, 1, 3);
        bytes32 h = TestVaultOps.configurationHash(m);
        vm.expectRevert(VaultLib.BadBatch.selector);
        m.build(3, one, 0, h);
        one = TestVaultOps.proposals(m, 1, 5);
        vm.expectRevert(VaultLib.BadBatch.selector);
        m.build(5, one, 0, h);
        vm.stopPrank();

        vm.prank(bob);
        vm.expectRevert(Ownable.Unauthorized.selector);
        m.setDesign(3 << 24);
        vm.startPrank(alice);
        vm.expectRevert(PackAccount.InvalidDesign.selector);
        m.setDesign(1 << 16); // 0.02 ETH packs do not exist
        vm.expectRevert(PackAccount.InvalidDesign.selector);
        m.setDesign(1 << 248);
        m.setDesign(3 << 24 | 1 << 40);
        vm.stopPrank();
        vm.prank(keeper);
        TestVaultOps.restock(m, 1, 3, 0);
        assertEq(m.recipeCount(3), 3, "a raised count builds again");

        bytes32 e2 = TestVaultOps.factoryHash(factory, p);
        vm.prank(alice);
        vm.expectRevert(PackAccount.InvalidDesign.selector);
        factory.create{value: 1 ether}(alice, p, uint256(1) << 8, e2);
    }

    /// @dev Audit B E1: a build may not spend the backing booked for a returned pack (reuse first).
    function test_buildCannotSpendReturnedPackBacking() public {
        VaultLib.Params memory p = managerParams();
        p.packUnitsMask = uint64(1 << 3 | 1 << 5);
        bytes32 expected = TestVaultOps.factoryHash(factory, p);
        vm.prank(alice);
        PackManager m = factory.create{value: 1 ether}(alice, p, uint256(1) << 24 | uint256(1) << 40, expected);
        vm.prank(keeper);
        TestVaultOps.restock(m, 1, 3, 0);
        uint256[] memory ids = TestVaultOps.open(m);
        vm.prank(alice);
        m.unlistForWithdrawal(ids);
        uint256 booked = m.idleFunding();
        assertGt(booked, 0, "returned pack books its backing");
        assertEq(m.idlePackCount(), 1);

        // Cash for exactly one 0.05 ETH build above the reserve, so not also the returned pack's backing.
        uint256[] memory five = TestVaultOps.proposals(m, 1, 5);
        uint256 need5 = 0.05 ether + m.buildCost(5) + five[0] + 0.001 ether;
        uint256 target = m.operatingReserve() + need5;
        assertLt(0.001 ether, booked);
        vm.prank(alice);
        m.withdraw(alice, address(m).balance - target);
        assertEq(address(m).balance, target);

        uint256 supply0 = SHAPES.totalSupply();
        bytes32 h = TestVaultOps.configurationHash(m);
        vm.prank(keeper);
        vm.expectRevert(VaultLib.InsufficientBacking.selector);
        m.build(5, five, 0, h);
        assertEq(SHAPES.totalSupply(), supply0, "no fresh mint while the returned pack waits");

        vm.prank(keeper);
        TestVaultOps.list(m, 1, 0);
        assertEq(m.idlePackCount(), 0, "the returned pack relists intact");
        assertEq(m.idleFunding(), 0);
        assertEq(SHAPES.totalSupply(), supply0, "relisting mints nothing");
    }

    // ------------------------------------------------------------------ owner controls

    function test_onlyOwnerControls_andHandover() public {
        PackManager m = _create(alice, 1 ether);
        address[3] memory others = [bob, keeper, address(factory)];

        VaultLib.Params memory p = managerParams();
        for (uint256 i; i < others.length; ++i) {
            vm.startPrank(others[i]);
            vm.expectRevert(Ownable.Unauthorized.selector);
            m.withdraw(others[i], 1);
            vm.expectRevert(Ownable.Unauthorized.selector);
            m.withdrawPacks(others[i], 1);
            vm.expectRevert(Ownable.Unauthorized.selector);
            m.rescue(IERC721Min(address(PACKS)), 1, others[i]);
            bytes32 _expected0 = TestVaultOps.configurationHash(m);
            vm.expectRevert(Ownable.Unauthorized.selector);
            m.setParams(p, _expected0);
            vm.expectRevert(Ownable.Unauthorized.selector);
            m.setListingPaused(true);
            vm.expectRevert(Ownable.Unauthorized.selector);
            m.setExiting(true);
            vm.stopPrank();
        }
        vm.startPrank(alice);
        vm.expectRevert(Ownable.Unauthorized.selector);
        m.transferOwnership(bob);
        vm.expectRevert(Ownable.Unauthorized.selector);
        m.renounceOwnership();
        vm.stopPrank();
        // Two-step handover: the new key asks, the owner completes.
        vm.prank(bob);
        m.requestOwnershipHandover();
        vm.prank(alice);
        m.completeOwnershipHandover(bob);
        assertEq(m.owner(), bob);
        vm.prank(alice);
        vm.expectRevert(Ownable.Unauthorized.selector);
        m.withdraw(alice, 1);
        uint256 before = bob.balance;
        vm.prank(bob);
        m.withdraw(bob, 0.5 ether);
        assertEq(bob.balance - before, 0.5 ether);
    }

    // ------------------------------------------------------------------ lifecycle

    function test_lifecycle_buildExitWithdrawEverything() public {
        PackManager m = _create(alice, 1 ether);
        uint256 start = address(m).balance;
        uint256 supply0 = SHAPES.totalSupply();
        uint256 k0 = keeper.balance;
        // Historical six-unit reuse: each position needs 0.06 principal, two paid mint fees
        // and backing at the account owner's selected ratio.
        uint256 pay = _build(m, 7);
        assertEq(m.openListingCount(), 7);
        assertEq(m.idlePackCount(), 0, "build lists at once");
        assertEq(SHAPES.totalSupply() - supply0, 14, "two paid primary mints per pack");
        uint256 backing = _sumBacking(m);
        assertEq(keeper.balance - k0, pay, "keeper paid by quote");
        assertGt(pay, 0);
        assertEq(start - address(m).balance, 7 * (P + FEE_PER_PACK) + backing + pay, "every wei of the build");
        uint256[] memory packIds = new uint256[](7);
        for (uint256 i; i < 7; ++i) {
            uint256 id = m.openListingAt(i);
            (, address depositor,, uint256 packId,, uint256 value,,,,, uint8 status) = FWA.listings(id);
            assertEq(depositor, address(m), "the manager is the FWA depositor");
            assertEq(status, LISTING_ACTIVE);
            assertEq(value, m.position(id).backing);
            assertEq(PACKS.valueOf(packId), P);
            assertGe(value * 9_500, P * 10_000, "each actual backing covers the pack at FWA's maximum settlement fee");
            packIds[i] = packId;
        }
        VaultLib.Params memory active = m.getParams();
        (, uint256 b, bool admitted) = m.edge(UNITS);
        assertTrue(admitted, "owner-selected ratio meets the live new-build gate");
        assertEq(b, P * active.backingRatioBps / 10_000 / 10_000 * 10_000,
            "backing follows the account owner's ratio, without requiring a buyer keep preference");
        assertTrue(FWA.canDeposit(address(PACKS)), "real collection admission is open");
        assertTrue(FWA.oracleExemptCollections(address(PACKS)), "this ratio quote is uncapped on the real fork");

        // The owner withdraws spare cash at any time.
        uint256 spare = address(m).balance;
        uint256 a0 = alice.balance;
        vm.prank(alice);
        m.withdraw(alice, spare);
        assertEq(alice.balance - a0, spare);
        assertEq(address(m).balance, 0);

        // Exit: anyone unlists, unpaid (owner decision: keepers are not paid for exits).
        vm.prank(alice);
        m.setExiting(true);
        assertTrue(m.listingPaused());
        uint256[] memory ids = TestVaultOps.open(m);
        uint256 b0 = bob.balance;
        vm.prank(bob);
        uint256 exitPay = TestVaultOps.unlist(m, ids, 0);
        assertEq(exitPay, 0, "exit work is unpaid");
        assertEq(bob.balance - b0, exitPay);
        assertEq(m.openListingCount(), 0);
        assertEq(m.idlePackCount(), 7);
        assertEq(address(m).balance, backing - exitPay, "every backing returned exactly, less exit pay");

        // Packs leave as NFTs; ETH leaves by withdrawal. Nothing remains.
        vm.prank(alice);
        m.withdrawPacks(alice, 7);
        for (uint256 i; i < 7; ++i) assertEq(PACKS.ownerOf(packIds[i]), alice);
        vm.prank(alice);
        m.withdraw(alice, backing - exitPay);
        (uint256 tracked, uint256 idle,,,,) = m.totals();
        assertEq(tracked + idle + address(m).balance, 0, "empty book, empty balance");
        // Owner round trip: in 1 ETH; out spare + returned backing in ETH and 7 x 0.06 in packs.
        // Spent: 14 mint fees to the Shapes creator and the two keeper payments, nothing else.
        assertEq(spare + (backing - exitPay) + 7 * P + 7 * FEE_PER_PACK + pay + exitPay, start, "every wei");
    }

    /// @dev FWA's owner removes ShapePacks from the whitelist with packs listed. New exposure stops
    ///      (no cap means no build and no relist); every exit path still returns every wei and pack.
    function test_dewhitelistedPacksNeverBrickExit() public {
        PackManager m = _create(alice, 1 ether);
        _build(m, 3);
        uint256 backing = _sumBacking(m);
        address[] memory cols = new address[](1);
        cols[0] = address(PACKS);
        vm.prank(IOwnable(address(FWA)).owner());
        IFwaPurchaser(address(FWA)).setCollectionsWhitelisted(cols, false);
        assertFalse(FWA.canDeposit(address(PACKS)), "real FWA removal");
        (,, bool admitted) = m.edge(UNITS);
        assertFalse(admitted, "no new exposure once the collection is removed");
        uint256[] memory planned = new uint256[](1);
        planned[0] = 0.07 ether;
        bytes32 h = m.configurationHash();
        vm.prank(keeper);
        vm.expectRevert(VaultLib.InvalidBacking.selector);
        m.build(UNITS, planned, 0, h);

        // Owner pulls one pack: it returns, and relisting it is refused, not stuck.
        uint256[] memory ids = TestVaultOps.open(m);
        vm.prank(alice);
        m.unlistForWithdrawal(_first(ids));
        assertEq(m.idlePackCount(), 1);
        h = m.configurationHash();
        vm.prank(keeper);
        vm.expectRevert();
        m.list(planned, 0, h);

        // Exit the rest unpaid, then every pack and every wei leaves.
        vm.prank(alice);
        m.setExiting(true);
        ids = TestVaultOps.open(m);
        vm.prank(bob);
        assertEq(TestVaultOps.unlist(m, ids, 0), 0, "exit work is unpaid");
        assertEq(m.openListingCount(), 0);
        assertEq(m.idlePackCount(), 3);
        vm.prank(alice);
        m.withdrawPacks(alice, 3);
        uint256 cash = address(m).balance;
        assertGe(cash, backing, "every backing returned");
        vm.prank(alice);
        m.withdraw(alice, cash);
        (uint256 tracked, uint256 idle,,,,) = m.totals();
        assertEq(tracked + idle + address(m).balance, 0, "empty book, empty balance");
    }

    function _first(uint256[] memory ids) internal pure returns (uint256[] memory one) {
        one = new uint256[](1);
        one[0] = ids[0];
    }

    function test_pauseStopsBuildsNotMaintenance() public {
        PackManager m = _create(alice, 1 ether);
        _build(m, 2);
        vm.prank(alice);
        m.setListingPaused(true);
        uint256[] memory quotes = TestVaultOps.proposals(m, 1, UNITS);
        bytes32 _expected1 = TestVaultOps.configurationHash(m);
        vm.prank(keeper);
        vm.expectRevert(StrategyLib.Paused.selector);
        m.build(UNITS, quotes, 0, _expected1);
        // Stopping paid automation: zero budgets. Strategy work then pays nothing.
        VaultLib.Params memory p = managerParams();
        (p.routineCap, p.routineRate) = (0, 0);
        bytes32 _expected2 = TestVaultOps.configurationHash(m);
        vm.prank(alice);
        m.setParams(p, _expected2);
        assertEq(m.budget(), 0);
        vm.prank(alice);
        m.setListingPaused(false);
        uint256 k0 = keeper.balance;
        bytes32 _expected3 = TestVaultOps.configurationHash(m);
        vm.prank(keeper);
        vm.expectRevert(StrategyLib.Payment.selector);
        m.build(UNITS, quotes, 1, _expected3); // a keeper demanding pay is refused before any work
        bytes32 _expected4 = TestVaultOps.configurationHash(m);
        vm.prank(alice);
        m.build(UNITS, quotes, 0, _expected4); // the owner can always run it unpaid
        assertEq(keeper.balance, k0);
        assertEq(m.openListingCount(), 3);
    }

    // ------------------------------------------------------------------ isolation

    function test_isolation_managersAndVault() public {
        // Pooled vault with a priced deposit, and two managers of different sizes.
        bytes32 _expected5 = TestVaultOps.configurationHash(vault);
        vm.prank(bob);
        vault.deposit{value: vault.requestCharge() + 2 ether}(_expected5);
        toBlackout();
        checkpoint();
        toOpen();
        PackManager a = _create(alice, 1 ether);
        PackManager c = _create(carol, 0.5 ether);
        _build(vault, 4);
        uint256 cBal = address(c).balance;
        uint256 vBal = address(vault).balance;
        uint256 aBal = address(a).balance;
        uint256 aPay = _build(a, 3);
        assertEq(address(c).balance, cBal, "A's build never touches C");
        assertEq(address(vault).balance, vBal, "A's build never touches the vault");
        assertEq(aBal - address(a).balance, 3 * (P + FEE_PER_PACK) + _sumBacking(a) + aPay, "A pays only its own work");
        _build(c, 2);
        assertEq(a.openListingCount(), 3);
        assertEq(c.openListingCount(), 2);
        assertEq(vault.openListingCount(), 4);
        // Different books list at the identical target backing; nothing couples their listings.
        uint256 shared = a.position(a.openListingAt(0)).backing;
        assertEq(shared, c.position(c.openListingAt(0)).backing, "same live target");
        // Owners cannot reach other accounts' assets: C's packs sit in FWA custody under C.
        (,,, uint256 cPack,,,,,,,) = FWA.listings(c.openListingAt(0));
        vm.prank(alice);
        vm.expectRevert();
        a.rescue(IERC721Min(address(PACKS)), cPack, alice);
        vm.prank(alice);
        vm.expectRevert();
        a.withdraw(alice, address(a).balance + 1);
        // C's exit leaves A and the vault untouched.
        vm.prank(carol);
        c.setExiting(true);
        uint256[] memory cIds = TestVaultOps.open(c);
        vm.prank(keeper);
        TestVaultOps.unlist(c, cIds, 0);
        assertEq(a.openListingCount(), 3);
        assertEq(vault.openListingCount(), 4);
        assertFalse(a.windingDown());
        uint256[] memory aIds = TestVaultOps.open(a);
        bytes32 _expected6 = TestVaultOps.configurationHash(a);
        vm.prank(keeper);
        vm.expectRevert(StrategyLib.UnlistNotAllowed.selector);
        a.unlist(aIds, 0, _expected6);
    }

    // ------------------------------------------------------------------ FWA's pushed ETH

    /// @dev A kick refund reaches a clone's empty receive() through two DELEGATECALLs under FWA's
    ///      100,000 gas stipend; the ETH simply joins the balance and the kick is classified at sync.
    function test_coldKickRefundUnderStipend() public {
        PackManager a = _create(alice, 1 ether);
        PackManager c = _create(carol, 1 ether);
        _build(a, 1);
        _build(c, 1);
        uint256 id = a.openListingAt(0);
        uint256 backing = a.position(id).backing;
        uint256 cBefore = address(c).balance;
        // FWA's owner lifts the exemption and the oracle owner quotes a floor below the backing.
        vm.prank(IOwnable(address(FWA)).owner());
        IFwaAdmin(address(FWA)).setOracleExemptCollection(address(PACKS), false);
        setPackAsk(0.03 ether);
        vm.warp(block.timestamp + 7 hours); // the quote outlives FWA's challenge period
        vm.roll(block.number + 7 * 300);
        toBlackout(); // kicks happen only in FWA's purchase blackout
        uint256 before = address(a).balance;
        vm.cool(address(a));
        vm.cool(address(factory.implementation()));
        vm.cool(address(FWA));
        vm.cool(address(PACKS));
        IFwaAdmin(address(FWA)).kickListing(id);
        assertEq(address(a).balance - before, backing, "full backing refunded into receive()");
        assertEq(address(c).balance, cBefore, "another manager is untouched");
        uint256[] memory one = new uint256[](1);
        one[0] = id;
        bytes32 _expected7 = TestVaultOps.configurationHash(a);
        vm.prank(keeper);
        a.sync(one, 0, 0, _expected7);
        assertEq(a.idlePackCount(), 1, "kicked pack back in inventory");
        assertEq(a.openListingCount(), 0);
    }

    /// @dev A keeper that re-enters from its payment cannot reach any guarded entry point; the
    ///      failed re-entry leaves the manager's book and cash exactly as the completed work left them.
    function test_reentrantKeeperGetsNothingExtra() public {
        PackManager m = _create(alice, 1 ether);
        ReentrantKeeper attacker = new ReentrantKeeper(m);
        uint256[] memory quotes = TestVaultOps.proposals(m, 1, UNITS);
        uint256 before = address(m).balance;
        uint256 pay = attacker.attack(UNITS, quotes);
        assertGt(pay, 0);
        assertEq(attacker.reentered(), 0, "every re-entry reverted");
        assertEq(attacker.attempts(), 3);
        assertEq(address(attacker).balance, pay, "paid exactly the quote once");
        assertEq(m.openListingCount(), 1);
        assertEq(before - address(m).balance, P + FEE_PER_PACK + m.position(m.openListingAt(0)).backing + pay);
    }

    /// @dev ETH from anyone else, or forced in, just becomes the owner's free ETH.
    function test_plainEthIsFreeEth() public {
        PackManager a = _create(alice, 0);
        vm.prank(bob);
        (bool ok,) = address(a).call{value: 0.3 ether}("");
        assertTrue(ok);
        assertEq(a.freeEth(), 0.3 ether);
        assertEq(a.idleEth(), 0.3 ether - managerParams().reserve);
    }

    /// @dev Shapes, or any NFT other than packs, are refused by the safe-transfer hook.
    function test_onlyPackNftsAccepted() public {
        PackManager a = _create(alice, 0);
        vm.prank(address(SHAPES));
        vm.expectRevert(PackAccount.UnknownNft.selector);
        a.onERC721Received(alice, alice, 1, "");
        vm.prank(address(PACKS));
        assertEq(a.onERC721Received(alice, alice, 1, ""), PackAccount.onERC721Received.selector);
    }
}

/// @dev Attacker keeper: on receiving pay, tries to re-enter build, sync and withdraw.
contract ReentrantKeeper {
    PackManager immutable m;
    uint256 public attempts;
    uint256 public reentered;
    uint256 units;
    uint256[] quotes;

    constructor(PackManager m_) {
        m = m_;
    }

    function attack(uint256 u, uint256[] calldata q) external returns (uint256) {
        (units, quotes) = (u, q);
        bytes32 _expected16 = TestVaultOps.configurationHash(m);
        return m.build(u, q, 0, _expected16);
    }

    receive() external payable {
        if (attempts != 0) return;
        attempts = 3;
        bytes32 _expected17 = TestVaultOps.configurationHash(m);
        try m.build(units, quotes, 0, _expected17) { ++reentered; } catch {}
        bytes32 _expected18 = TestVaultOps.configurationHash(m);
        try m.sync(new uint256[](0), 0, 0, _expected18) { ++reentered; } catch {}
        try m.withdraw(address(this), 1) { ++reentered; } catch {}
    }
}
