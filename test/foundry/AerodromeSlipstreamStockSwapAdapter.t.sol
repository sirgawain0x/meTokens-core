// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AerodromeSlipstreamStockSwapAdapter, ISlipstreamSwapRouter} from "../../contracts/adapters/AerodromeSlipstreamStockSwapAdapter.sol";

interface VmAero {
    function prank(address) external;

    function startPrank(address) external;

    function stopPrank() external;

    function expectRevert(bytes calldata) external;

    function skip(bool) external;
}

contract MockERC20Aero is ERC20 {
    uint8 private immutable _dec;

    constructor(
        string memory n,
        string memory s,
        uint8 d
    ) ERC20(n, s) {
        _dec = d;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockSlipstreamRouter is ISlipstreamSwapRouter {
    int24 public lastTickSpacing;
    uint256 public lastDeadline;
    uint256 public rateNum = 1;
    uint256 public rateDen = 1;
    uint256 public spendBps = 10_000;

    function setRate(uint256 num, uint256 den) external {
        rateNum = num;
        rateDen = den;
    }

    function setSpendBps(uint256 bps) external {
        spendBps = bps;
    }

    function exactInputSingle(ExactInputSingleParams calldata params)
        external
        payable
        override
        returns (uint256 amountOut)
    {
        require(block.timestamp <= params.deadline, "router deadline");
        lastTickSpacing = params.tickSpacing;
        lastDeadline = params.deadline;

        uint256 toSpend = (params.amountIn * spendBps) / 10_000;
        IERC20(params.tokenIn).transferFrom(msg.sender, address(this), toSpend);

        amountOut = (toSpend * rateNum) / rateDen;
        require(amountOut >= params.amountOutMinimum, "router minOut");
        MockERC20Aero(params.tokenOut).mint(params.recipient, amountOut);
    }
}

contract AerodromeSlipstreamStockSwapAdapterTest {
    VmAero internal constant vm =
        VmAero(address(uint160(uint256(keccak256("hevm cheat code")))));

    // Base Mainnet live addresses for fork smoke tests
    address internal constant BASE_USDC =
        0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant BASE_USDC_WHALE =
        0x3304E22DDaa22bCdC5fCa2269b418046aE7b566A;
    address internal constant BASE_DROMOS_ROUTER =
        0x9Ee35Bf1bd69a03c6F0393582030fCe8Bb93D418;
    address internal constant BASE_NVDAC =
        0xb20000000000000000000078ee7ce2fE4908108C;
    address internal constant BASE_TSLAC =
        0xb2000000000000000000001e800a7f5189430cD0;

    MockERC20Aero internal tokenA;
    MockERC20Aero internal tokenB;
    MockERC20Aero internal tokenC;
    MockSlipstreamRouter internal router;
    AerodromeSlipstreamStockSwapAdapter internal adapter;

    function setUp() public {
        tokenA = new MockERC20Aero("USDC", "USDC", 6);
        tokenB = new MockERC20Aero("WETH", "WETH", 18);
        tokenC = new MockERC20Aero("NVDAc", "NVDAc", 8);
        router = new MockSlipstreamRouter();
        adapter = new AerodromeSlipstreamStockSwapAdapter(address(router));
    }

    function test_SingleHop_SuccessAndZeroResidualAllowance() public {
        tokenA.mint(address(this), 1_000e6);
        tokenA.approve(address(adapter), 1_000e6);
        router.setRate(2, 1);

        uint256 out = adapter.swapExactInput(
            address(tokenA),
            address(tokenC),
            1_000e6,
            2_000e6,
            address(this),
            block.timestamp + 60,
            abi.encode(int24(10))
        );

        require(out == 2_000e6, "wrong out");
        require(
            tokenC.balanceOf(address(this)) == 2_000e6,
            "wrong recipient bal"
        );
        require(router.lastTickSpacing() == 10, "wrong tickSpacing");
        require(
            tokenA.allowance(address(adapter), address(router)) == 0,
            "non-zero allowance"
        );
    }

    function test_SingleHop_RefundsUnspentInput() public {
        tokenA.mint(address(this), 1_000e6);
        tokenA.approve(address(adapter), 1_000e6);
        router.setSpendBps(7_500); // router spends 75%

        uint256 out = adapter.swapExactInput(
            address(tokenA),
            address(tokenC),
            1_000e6,
            750e6,
            address(this),
            block.timestamp + 60,
            abi.encode(int24(10))
        );

        require(out == 750e6, "wrong out");
        require(
            tokenA.balanceOf(address(this)) == 250e6,
            "unspent not refunded"
        );
        require(tokenA.balanceOf(address(adapter)) == 0, "adapter kept funds");
    }

    function test_MultiHop_TwoHopsSuccess() public {
        tokenA.mint(address(this), 500e6);
        tokenA.approve(address(adapter), 500e6);
        router.setRate(2, 1); // 2x per hop -> 4x total

        bytes memory path = abi.encodePacked(
            address(tokenA),
            int24(10),
            address(tokenB),
            int24(50),
            address(tokenC)
        );

        uint256 out = adapter.swapExactInput(
            address(tokenA),
            address(tokenC),
            500e6,
            2_000e6,
            address(this),
            block.timestamp + 60,
            path
        );

        require(out == 2_000e6, "wrong multi-hop out");
        require(tokenC.balanceOf(address(this)) == 2_000e6, "wrong final bal");
        require(
            tokenB.balanceOf(address(adapter)) == 0,
            "stranded intermediate"
        );
        require(router.lastTickSpacing() == 50, "wrong last tickSpacing");
    }

    function test_RevertWhen_ZeroOrNegativeTickSpacing() public {
        tokenA.mint(address(this), 100e6);
        tokenA.approve(address(adapter), 100e6);

        vm.expectRevert(bytes("invalid tickSpacing"));
        adapter.swapExactInput(
            address(tokenA),
            address(tokenC),
            100e6,
            1,
            address(this),
            block.timestamp + 60,
            abi.encode(int24(0))
        );

        vm.expectRevert(bytes("invalid tickSpacing"));
        adapter.swapExactInput(
            address(tokenA),
            address(tokenC),
            100e6,
            1,
            address(this),
            block.timestamp + 60,
            abi.encode(int24(-10))
        );
    }

    function test_RevertWhen_DeadlineExpired() public {
        tokenA.mint(address(this), 100e6);
        tokenA.approve(address(adapter), 100e6);

        vm.expectRevert(bytes("deadline expired"));
        adapter.swapExactInput(
            address(tokenA),
            address(tokenC),
            100e6,
            1,
            address(this),
            block.timestamp - 1,
            abi.encode(int24(10))
        );
    }

    function test_RevertWhen_PathEndpointMismatch() public {
        tokenA.mint(address(this), 100e6);
        tokenA.approve(address(adapter), 100e6);

        bytes memory badPath = abi.encodePacked(
            address(tokenB),
            int24(10),
            address(tokenC)
        );

        vm.expectRevert(bytes("path tokenIn mismatch"));
        adapter.swapExactInput(
            address(tokenA),
            address(tokenC),
            100e6,
            1,
            address(this),
            block.timestamp + 60,
            badPath
        );
    }

    function test_RevertWhen_PartialIntermediateHop() public {
        tokenA.mint(address(this), 500e6);
        tokenA.approve(address(adapter), 500e6);
        router.setSpendBps(8_000);

        bytes memory path = abi.encodePacked(
            address(tokenA),
            int24(10),
            address(tokenB),
            int24(10),
            address(tokenC)
        );

        vm.expectRevert(bytes("partial intermediate hop"));
        adapter.swapExactInput(
            address(tokenA),
            address(tokenC),
            500e6,
            1,
            address(this),
            block.timestamp + 60,
            path
        );
    }

    /// @notice Live Base Mainnet fork test exercising real Aero Slipstream tickSpacing=10 pools
    ///         for both NVDAc ($4.3M pool) and TSLAc ($316K pool, Aero-only vs UniV3).
    function test_BaseMainnetFork_LiveAeroSlipstreamSwaps_NVDAcAndTSLAc()
        public
    {
        if (block.chainid != 8453) {
            vm.skip(true);
            return;
        }

        AerodromeSlipstreamStockSwapAdapter liveAdapter = new AerodromeSlipstreamStockSwapAdapter(
                BASE_DROMOS_ROUTER
            );

        uint256 usdcAmount = 100e6; // $100 USDC round-trip each
        vm.startPrank(BASE_USDC_WHALE);

        // 1. USDC -> NVDAc -> USDC on Aero tickSpacing=10
        IERC20(BASE_USDC).approve(address(liveAdapter), usdcAmount);
        uint256 nvdaOut = liveAdapter.swapExactInput(
            BASE_USDC,
            BASE_NVDAC,
            usdcAmount,
            1,
            BASE_USDC_WHALE,
            block.timestamp + 300,
            abi.encode(int24(10))
        );
        require(nvdaOut > 0, "zero NVDAc out");

        IERC20(BASE_NVDAC).approve(address(liveAdapter), nvdaOut);
        uint256 usdcBack1 = liveAdapter.swapExactInput(
            BASE_NVDAC,
            BASE_USDC,
            nvdaOut,
            95e6, // allow <5% round-trip fee+spread
            BASE_USDC_WHALE,
            block.timestamp + 300,
            abi.encode(int24(10))
        );
        require(usdcBack1 >= 95e6, "high NVDAc slippage");

        // 2. USDC -> TSLAc -> USDC on Aero tickSpacing=10 (Aero-only token)
        IERC20(BASE_USDC).approve(address(liveAdapter), usdcAmount);
        uint256 tslaOut = liveAdapter.swapExactInput(
            BASE_USDC,
            BASE_TSLAC,
            usdcAmount,
            1,
            BASE_USDC_WHALE,
            block.timestamp + 300,
            abi.encode(int24(10))
        );
        require(tslaOut > 0, "zero TSLAc out");

        IERC20(BASE_TSLAC).approve(address(liveAdapter), tslaOut);
        uint256 usdcBack2 = liveAdapter.swapExactInput(
            BASE_TSLAC,
            BASE_USDC,
            tslaOut,
            95e6,
            BASE_USDC_WHALE,
            block.timestamp + 300,
            abi.encode(int24(10))
        );
        require(usdcBack2 >= 95e6, "high TSLAc slippage");

        vm.stopPrank();
    }
}
