// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {IStockFacet} from "../contracts/interfaces/IStockFacet.sol";
import {IAggregatorV3} from "../contracts/interfaces/IAggregatorV3.sol";
import {IB20Asset} from "../contracts/interfaces/IB20Asset.sol";
import {UpgradeStockFacetBase} from "./UpgradeStockFacetBase.s.sol";

interface VmApproveStock {
    function envAddress(string calldata name) external view returns (address);

    function envOr(string calldata name, string calldata defaultValue)
        external
        view
        returns (string memory);

    function prank(address) external;
}

interface IERC20MetadataView {
    function decimals() external view returns (uint8);

    function symbol() external view returns (string memory);
}

interface IAggregatorDescriptionView is IAggregatorV3 {
    function description() external view returns (string memory);
}

/// @title Reusable Treasury Safe `setStockAsset` Calldata Generator (Base Mainnet)
/// @notice Verifies on-chain token `decimals()`, live ERC-8056 `multiplier()`,
///         Chainlink USD feed freshness (against Diamond's `getMaxOracleStaleness()`),
///         and ticker-to-feed description matching before simulating `setStockAsset`
///         as `TREASURY_SAFE` (0xf46F1BA19A9280F752a451d0973b047D81c63D70).
///
/// Usage (e.g. for AAPLc or NVDAc on Base Mainnet):
///   STOCK_ADDRESS=0x... PRICE_FEED=0x... \
///   forge script script/GenerateApproveStockCalldataBase.s.sol:GenerateApproveStockCalldataBase \
///     --sig "runCalldata()" --fork-url https://mainnet.base.org --hardfork base:Denim -vv
contract GenerateApproveStockCalldataBase is UpgradeStockFacetBase {
    VmApproveStock internal constant vmStock =
        VmApproveStock(address(uint160(uint256(keccak256("hevm cheat code")))));

    // Reviewed Base Mainnet Coinbase B20 stock tokens & Chainlink feeds
    // (BASE_GOOGLC & BASE_GOOGLC_FEED inherited from UpgradeStockFacetBase;
    // AAPLc & NVDAc cross-checked against BaseScan B20 contracts & Aave V4 Base Equities Hub feeds).
    address public constant BASE_AAPLC =
        0xb200000000000000000000C2e324d24d7eEcd1fb;
    address public constant BASE_AAPLC_FEED =
        0x787f13dEa48Db0897CbCDD985de77809D837F988;
    address public constant BASE_NVDAC =
        0xb20000000000000000000078ee7ce2fE4908108C;
    address public constant BASE_NVDAC_FEED =
        0x04689a41629776563E6822F76f2e57D148d28513;

    function _reviewedAllowlist(address stock)
        internal
        pure
        returns (
            address expectedFeed,
            string memory expectedDescription,
            bool isAllowlisted
        )
    {
        if (stock == BASE_GOOGLC) {
            return (BASE_GOOGLC_FEED, "", true);
        }
        if (stock == BASE_AAPLC) {
            return (BASE_AAPLC_FEED, "Coinbase AAPL", true);
        }
        if (stock == BASE_NVDAC) {
            return (BASE_NVDAC_FEED, "Coinbase NVDA", true);
        }
        return (address(0), "", false);
    }

    function _containsCaseInsensitive(
        string memory haystack,
        string memory needle
    ) internal pure returns (bool) {
        bytes memory h = bytes(haystack);
        bytes memory n = bytes(needle);
        if (n.length == 0 || n.length > h.length) return false;
        for (uint256 i = 0; i <= h.length - n.length; i++) {
            bool matched = true;
            for (uint256 j = 0; j < n.length; j++) {
                bytes1 hc = h[i + j];
                bytes1 nc = n[j];
                if (hc >= 0x61 && hc <= 0x7a) hc = bytes1(uint8(hc) - 32);
                if (nc >= 0x61 && nc <= 0x7a) nc = bytes1(uint8(nc) - 32);
                if (hc != nc) {
                    matched = false;
                    break;
                }
            }
            if (matched) return true;
        }
        return false;
    }

    function _stripTrailingLowerC(string memory sym)
        internal
        pure
        returns (string memory)
    {
        bytes memory b = bytes(sym);
        if (b.length > 1 && b[b.length - 1] == 0x63) {
            bytes memory trimmed = new bytes(b.length - 1);
            for (uint256 i = 0; i < b.length - 1; i++) {
                trimmed[i] = b[i];
            }
            return string(trimmed);
        }
        return sym;
    }

    struct ApprovalResult {
        address target;
        uint256 value;
        bytes safeCalldata;
        uint8 tokenDecimals;
        uint256 liveMultiplier;
        int256 liveFeedPrice;
        string feedDescription;
    }

    function runCalldata() external returns (ApprovalResult memory res) {
        address stock = vmStock.envAddress("STOCK_ADDRESS");
        address priceFeed = vmStock.envAddress("PRICE_FEED");

        require(stock != address(0), "STOCK_ADDRESS == 0");
        require(priceFeed != address(0), "PRICE_FEED == 0");

        // 1. Read actual on-chain token decimals & symbol
        res.tokenDecimals = IERC20MetadataView(stock).decimals();
        require(
            res.tokenDecimals > 0 && res.tokenDecimals <= 18,
            "invalid token decimals"
        );
        string memory baseTicker = _stripTrailingLowerC(
            IERC20MetadataView(stock).symbol()
        );

        // 2. Verify live Chainlink feed price, freshness, and ticker-to-feed pairing
        {
            uint256 maxStaleness = IStockFacet(DIAMOND).getMaxOracleStaleness();
            (, int256 answer, , uint256 updatedAt, ) = IAggregatorV3(priceFeed)
                .latestRoundData();
            require(answer > 0, "invalid priceFeed answer");
            require(updatedAt > 0, "incomplete priceFeed round");
            require(
                block.timestamp >= updatedAt &&
                    block.timestamp - updatedAt <= maxStaleness,
                "stale priceFeed"
            );
            res.liveFeedPrice = answer;
        }

        res.feedDescription = IAggregatorDescriptionView(priceFeed)
            .description();
        require(
            _containsCaseInsensitive(res.feedDescription, baseTicker),
            "priceFeed description does not match stock ticker"
        );

        {
            (
                address expectedFeed,
                string memory expectedDesc,
                bool isAllowlisted
            ) = _reviewedAllowlist(stock);
            if (isAllowlisted) {
                require(
                    priceFeed == expectedFeed,
                    "priceFeed != reviewed Base allowlist"
                );
                if (bytes(expectedDesc).length > 0) {
                    require(
                        keccak256(bytes(res.feedDescription)) ==
                            keccak256(bytes(expectedDesc)),
                        "priceFeed description != reviewed description"
                    );
                }
            } else {
                string memory operatorExpectedDesc = vmStock.envOr(
                    "EXPECTED_FEED_DESCRIPTION",
                    ""
                );
                require(
                    bytes(operatorExpectedDesc).length > 0,
                    "unlisted stock requires EXPECTED_FEED_DESCRIPTION"
                );
                require(
                    keccak256(bytes(res.feedDescription)) ==
                        keccak256(bytes(operatorExpectedDesc)),
                    "priceFeed description != EXPECTED_FEED_DESCRIPTION"
                );
            }
        }

        // 3. Verify live B20 ERC-8056 multiplier
        res.liveMultiplier = IB20Asset(stock).multiplier();
        require(res.liveMultiplier > 0, "invalid B20 multiplier");

        res.safeCalldata = abi.encodeWithSelector(
            IStockFacet.setStockAsset.selector,
            stock,
            true,
            res.tokenDecimals,
            priceFeed
        );

        // 4. Simulate executing from TREASURY_SAFE on the live Base fork
        vmStock.prank(TREASURY_SAFE);
        (bool ok, bytes memory ret) = DIAMOND.call(res.safeCalldata);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }

        IStockFacet.StockAssetConfig memory cfg = IStockFacet(DIAMOND)
            .getStockAssetConfig(stock);
        require(
            cfg.active &&
                cfg.decimals == res.tokenDecimals &&
                cfg.priceFeed == priceFeed,
            "post-approval config mismatch"
        );

        res.target = DIAMOND;
        res.value = 0;
    }
}
