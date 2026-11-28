// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

// Shared real-FWA/Shapes/ShapePacks interfaces and a real-pack filler, used by the fork suites to
// post genuine listings that preserve a historical acquisition's exact selection weight. The old
// receipt-identity probe and its tests were removed with the receipt mechanism (plain backing).

interface ReceiptFWA {
    struct Listing {
        address collection;
        address depositor;
        address purchaser;
        uint256 tokenId;
        uint256 weight;
        uint256 value;
        uint256 feeShare;
        uint256 feeDebt;
        uint256 slot;
        uint64 allocatedAt;
        uint8 status;
    }
    function listings(uint256 id) external view returns (Listing memory);
    function owner() external view returns (address);
    function ownerSettlementFeeBps() external view returns (uint256);
    function settlementWindow() external view returns (uint256);
    function unsettledAcquisitionCount() external view returns (uint256);
    function feeCredit(address depositor) external view returns (uint256);
    function accruedOwnerFees() external view returns (uint256);
    function floorOracle() external view returns (address);
    function stuckNFTRecipient(uint256 id) external view returns (address);
    function fwairListing(uint256 id) external view returns (bool);
    function listNFT(address collection, uint256 id) external payable returns (uint256);
    function keepNFT(uint256 id) external;
    function acceptDepositorBid(uint256 id) external;
    function relistNFT(uint256 id) external payable;
    function depositorReclaimBacking(uint256 id) external;
    function withdrawListing(uint256 id) external;
    function withdrawEarnings() external returns (uint256);
    function claimListingFees(uint256[] calldata ids) external returns (uint256);
    function processAcquisitions(uint256 maximum) external returns (uint256);
    function kickListing(uint256 id) external;
    function payoutFees() external returns (uint256);
    function setUint(uint256 key, uint256 value) external;
    function setAddr(uint256 key, address value) external;
    function setOracleExemptCollection(address collection, bool exempt) external;
}

interface ReceiptPacks {
    function createPack(uint256[] calldata ids, uint32[] calldata counts) external payable returns (uint256);
    function setApprovalForAll(address operator, bool approved) external;
    function ownerOf(uint256 id) external view returns (address);
    function valueOf(uint256 id) external view returns (uint256);
    function balanceOf(address owner) external view returns (uint256);
}

interface ReceiptShapes { function mintFee() external view returns (uint256); }

/// @dev Historical replay filler, with separate ownership from the account under test. The real
///      fixture's randomness depends on the EXACT total selection weight.
contract ReceiptFixtureFiller {
    ReceiptFWA private immutable fwa;
    ReceiptPacks private immutable packs;
    ReceiptShapes private immutable shapes;
    constructor(ReceiptFWA f, ReceiptPacks p, ReceiptShapes s) payable {
        fwa = f; packs = p; shapes = s;
        p.setApprovalForAll(address(f), true);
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
