// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {NOC_SafeAdapter, ISafe, AggregatorV3Interface} from "../src/NOC_SafeAdapter.sol";

// -----------------------------------------------------------------------------
// High-Fidelity Test Mocks (Safe, Chainlink, Fee-On-Transfer ERC20, Settlers)
// -----------------------------------------------------------------------------

contract TestToken is ERC20 {
    uint8 private immutable _dec;

    constructor(string memory name_, string memory symbol_, uint8 dec_) ERC20(name_, symbol_) {
        _dec = dec_;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract FeeOnTransferToken is ERC20 {
    uint256 public feeBps;

    constructor(uint256 _feeBps) ERC20("TaxToken", "TAX") {
        feeBps = _feeBps;
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0) && feeBps > 0) {
            uint256 fee = (value * feeBps) / 10_000;
            super._update(from, address(0xdead), fee);
            super._update(from, to, value - fee);
        } else {
            super._update(from, to, value);
        }
    }
}

/// @dev Mimics Safe Smart Account module execution & strictly rejects DelegateCall.
contract MockSafe is ISafe {
    mapping(address => bool) public enabledModules;
    bool public delegateCallAttempted;

    function enableModule(address module) external {
        enabledModules[module] = true;
    }

    function disableModule(address module) external {
        enabledModules[module] = false;
    }

    function execTransactionFromModule(
        address to,
        uint256 value,
        bytes calldata data,
        Operation operation
    ) external override returns (bool success) {
        if (!enabledModules[msg.sender]) return false;
        if (operation == Operation.DelegateCall) {
            delegateCallAttempted = true;
            revert("DelegateCall forbidden");
        }
        (success, ) = to.call{value: value}(data);
    }
}

contract MockChainlinkFeed is AggregatorV3Interface {
    uint8 public override decimals;
    int256 public answer;
    uint256 public startedAt;
    uint256 public updatedAt;
    uint80 public roundId;
    uint80 public answeredInRound;

    constructor(uint8 _decimals, int256 _answer) {
        decimals = _decimals;
        answer = _answer;
        roundId = 1;
        answeredInRound = 1;
        startedAt = block.timestamp;
        updatedAt = block.timestamp;
    }

    function setRound(int256 _answer, uint256 _startedAt, uint256 _updatedAt, uint80 _roundId, uint80 _answeredInRound)
        external
    {
        answer = _answer;
        startedAt = _startedAt;
        updatedAt = _updatedAt;
        roundId = _roundId;
        answeredInRound = _answeredInRound;
    }

    function latestRoundData()
        external
        view
        override
        returns (uint80, int256, uint256, uint256, uint80)
    {
        return (roundId, answer, startedAt, updatedAt, answeredInRound);
    }
}

contract MockAtomicSettler {
    bool public attemptReenter;
    NOC_SafeAdapter public adapter;

    function setReenter(NOC_SafeAdapter _adapter, bool _reenter) external {
        adapter = _adapter;
        attemptReenter = _reenter;
    }

    function settleSwap(address makerAsset, uint256 makerIn, address takerAsset, uint256 takerOut) external {
        IERC20(makerAsset).transferFrom(msg.sender, address(this), makerIn);
        if (attemptReenter) {
            adapter.executeAtomicRfq(takerAsset, makerAsset, 1, address(this), "");
        }
        IERC20(takerAsset).transfer(msg.sender, takerOut);
    }
}

/// @dev Mimics UniswapX V2/V3/Priority Reactor Direct Fill (`execute` without callback).
contract MockUniswapXReactor {
    function execute(
        address swapper,
        address inputToken,
        uint256 inputAmount,
        address outputToken,
        uint256 outputAmount,
        address outputRecipient
    ) external {
        // 1. Pull swapper's input token (Permit2) -> transfer to filler (msg.sender)
        IERC20(inputToken).transferFrom(swapper, msg.sender, inputAmount);
        // 2. Pull filler's output token via ERC-20 allowance -> transfer to outputRecipient
        IERC20(outputToken).transferFrom(msg.sender, outputRecipient, outputAmount);
    }
}

/// @dev Mimics LI.FI OIF two-contract same-chain atomic settlement (`OutputSettlerSimple` + `InputSettler`).
contract MockLiFiOutputSettler {
    mapping(bytes32 => address) public filledBy;

    function fill(
        bytes32 orderId,
        address outputToken,
        uint256 outputAmount,
        address recipient
    ) external {
        IERC20(outputToken).transferFrom(msg.sender, recipient, outputAmount);
        filledBy[orderId] = msg.sender;
    }
}

contract MockLiFiInputSettler {
    MockLiFiOutputSettler public immutable outputSettler;
    mapping(bytes32 => bool) public finalised;

    constructor(MockLiFiOutputSettler _outputSettler) {
        outputSettler = _outputSettler;
    }

    function finalise(
        bytes32 orderId,
        address inputToken,
        uint256 inputAmount,
        address payoutRecipient
    ) external {
        require(!finalised[orderId], "already finalised");
        require(outputSettler.filledBy(orderId) == msg.sender, "not filled by caller");
        finalised[orderId] = true;
        IERC20(inputToken).transfer(payoutRecipient, inputAmount);
    }
}

/// @dev Mimics 0x V2 decoupled `AllowanceHolder` + `Settler` (or 1inch Permit2 / CoW VaultRelayer).
contract MockAllowanceHolder {
    mapping(address => bool) public authorizedSettlers;

    function authorize(address s) external {
        authorizedSettlers[s] = true;
    }

    function transferFrom(address token, address owner, address recipient, uint256 amount) external {
        require(authorizedSettlers[msg.sender], "unauthorized settler");
        IERC20(token).transferFrom(owner, recipient, amount);
    }
}

contract MockZeroExSettler {
    MockAllowanceHolder public immutable allowanceHolder;

    constructor(MockAllowanceHolder _ah) {
        allowanceHolder = _ah;
    }

    function execute(
        address makerAsset,
        uint256 makerAmount,
        address takerAsset,
        uint256 takerAmount,
        address recipient
    ) external {
        allowanceHolder.transferFrom(makerAsset, msg.sender, recipient, makerAmount);
        IERC20(takerAsset).transfer(msg.sender, takerAmount);
    }
}

/// @dev Mimics CoW Protocol GPv2Settlement executing NOC_SafeAdapter.fillKyberRfq as a mid-interaction.
contract MockCoWGPv2Settlement {
    function settleWithMidInteraction(
        NOC_SafeAdapter adapter,
        address user,
        uint256 actualTakerAmount,
        NOC_SafeAdapter.KyberRfqOrder calldata order,
        bytes calldata sig
    ) external {
        // 1. Pull user's sellToken into GPv2Settlement (via VaultRelayer)
        IERC20(order.takerAsset).transferFrom(user, address(this), actualTakerAmount);
        // 2. Mid-interaction: approve NOC_SafeAdapter and fill directly (recipient = GPv2Settlement)
        IERC20(order.takerAsset).approve(address(adapter), actualTakerAmount);
        uint256 delivered = adapter.fillKyberRfq(actualTakerAmount, order, sig);
        // 3. Deliver buyToken from GPv2Settlement to user
        IERC20(order.makerAsset).transfer(user, delivered);
    }
}

/// @dev Mimics Arc Network Transaction Memo precompile/contract emitting reconciliation metadata.
contract MockArcMemo {
    event Memo(bytes32 indexed memoId, address indexed caller, bytes memoData);

    bytes32 public lastMemoId;
    bytes public lastMemoData;

    function emitMemo(bytes32 memoId, bytes calldata memoData) external {
        lastMemoId = memoId;
        lastMemoData = memoData;
        emit Memo(memoId, msg.sender, memoData);
    }
}

// -----------------------------------------------------------------------------
// Exhaustive Security, Functional & Fuzz Test Suite
// -----------------------------------------------------------------------------

contract NOCSafeAdapterTest is Test {
    MockSafe internal safe;
    NOC_SafeAdapter internal adapter;

    TestToken internal usdc; // 6 decimals
    TestToken internal weth; // 18 decimals
    TestToken internal cbbtc; // 8 decimals
    TestToken internal wmon; // 18 decimals

    MockChainlinkFeed internal usdcFeed;
    MockChainlinkFeed internal wethFeed;
    MockChainlinkFeed internal cbbtcFeed;
    MockChainlinkFeed internal wmonFeed;
    MockChainlinkFeed internal seqFeed;

    MockAtomicSettler internal settler;

    uint256 internal operatorPk = 0xA11CE;
    address internal operator;
    address internal kyberExecutor = 0x8F10B468b06c6FD214B65F87778827F7D113f996;
    address internal feeRecipient = makeAddr("nocFeeTreasury");
    address internal alphaFeeRecipient = makeAddr("kyberAlphaFeeEscrow");
    address internal userRecipient = makeAddr("endUser");
    address internal attacker = makeAddr("attacker");

    uint256 internal constant USDC_FLOOR = 500_000 * 1e6; // $500k inviolable USDC floor
    uint16 internal constant MAX_DEV_BPS = 50; // 0.50% max oracle deviation
    uint32 internal constant MAX_STALE = 3600;

    function setUp() public {
        vm.warp(1_800_000_000);
        operator = vm.addr(operatorPk);

        safe = new MockSafe();
        usdc = new TestToken("USD Coin", "USDC", 6);
        weth = new TestToken("Wrapped Ether", "WETH", 18);
        cbbtc = new TestToken("Coinbase BTC", "cbBTC", 8);
        wmon = new TestToken("Wrapped MON", "WMON", 18);

        // Chainlink 8-decimal USD feeds
        usdcFeed = new MockChainlinkFeed(8, 1e8); // $1.00
        wethFeed = new MockChainlinkFeed(8, 3_000e8); // $3,000.00
        cbbtcFeed = new MockChainlinkFeed(8, 90_000e8); // $90,000.00
        wmonFeed = new MockChainlinkFeed(8, 0.01e8); // $0.01
        seqFeed = new MockChainlinkFeed(0, 0); // 0 = sequencer UP
        seqFeed.setRound(0, block.timestamp - 7200, block.timestamp, 1, 1);

        adapter = new NOC_SafeAdapter(
            address(safe),
            operator,
            feeRecipient,
            alphaFeeRecipient,
            MAX_DEV_BPS,
            address(seqFeed),
            3600
        );

        settler = new MockAtomicSettler();

        // Client Safe enables NOC_SafeAdapter as a scoped Safe Module & sets policy
        safe.enableModule(address(adapter));

        vm.startPrank(address(safe));
        adapter.setRfqSender(kyberExecutor, true);
        adapter.setSettler(address(settler), true);
        adapter.setTokenConfig(address(usdc), address(usdcFeed), 6, MAX_STALE, USDC_FLOOR, true);
        adapter.setTokenConfig(address(weth), address(wethFeed), 18, MAX_STALE, 0, true);
        adapter.setTokenConfig(address(cbbtc), address(cbbtcFeed), 8, MAX_STALE, 0, true);
        adapter.setTokenConfig(address(wmon), address(wmonFeed), 18, MAX_STALE, 0, true);
        vm.stopPrank();

        // Fund client Safe: $1,000,000 USDC ($500k above floor), 100 WETH, 5 cbBTC, 10M WMON
        usdc.mint(address(safe), 1_000_000 * 1e6);
        weth.mint(address(safe), 100 * 1e18);
        cbbtc.mint(address(safe), 5 * 1e8);
        wmon.mint(address(safe), 10_000_000 * 1e18);

        // Fund KyberSwap executor & MockSettler with counterparty liquidity
        usdc.mint(kyberExecutor, 5_000_000 * 1e6);
        weth.mint(kyberExecutor, 500 * 1e18);
        cbbtc.mint(kyberExecutor, 20 * 1e8);
        wmon.mint(kyberExecutor, 50_000_000 * 1e18);

        vm.startPrank(kyberExecutor);
        usdc.approve(address(adapter), type(uint256).max);
        weth.approve(address(adapter), type(uint256).max);
        cbbtc.approve(address(adapter), type(uint256).max);
        wmon.approve(address(adapter), type(uint256).max);
        vm.stopPrank();

        usdc.mint(address(settler), 5_000_000 * 1e6);
        weth.mint(address(settler), 500 * 1e18);
    }

    function _signOrder(NOC_SafeAdapter.KyberRfqOrder memory order) internal view returns (bytes memory) {
        bytes32 digest = adapter.hashKyberOrder(order);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(operatorPk, digest);
        return abi.encodePacked(r, s, v);
    }

    // -------------------------------------------------------------------------
    // 1. Happy Path & KyberSwap amountInOffset = 4 Byte-Level Proof
    // -------------------------------------------------------------------------

    function test_kyberRfq_exactFill_zeroCustody() public {
        // User sells 3,005 USDC -> buys 1 WETH ($3,000 oracle, +$5 spread to Safe)
        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(weth),
            signedTakerAmount: 3_005 * 1e6,
            signedMakerAmount: 1 * 1e18,
            signedAlphaFeeMaker: 0,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 1001
        });
        bytes memory sig = _signOrder(order);

        uint256 safeUsdcBefore = usdc.balanceOf(address(safe));
        uint256 safeWethBefore = weth.balanceOf(address(safe));

        vm.prank(kyberExecutor);
        uint256 delivered = adapter.fillKyberRfq(order.signedTakerAmount, order, sig);

        assertEq(delivered, 1 * 1e18);
        assertEq(weth.balanceOf(userRecipient), 1 * 1e18);
        assertEq(usdc.balanceOf(address(safe)), safeUsdcBefore + 3_005 * 1e6);
        assertEq(weth.balanceOf(address(safe)), safeWethBefore - 1 * 1e18);

        // Zero-Custody Invariant: adapter NEVER holds 1 wei
        assertEq(usdc.balanceOf(address(adapter)), 0);
        assertEq(weth.balanceOf(address(adapter)), 0);
        assertFalse(safe.delegateCallAttempted());
    }

    function test_kyberRfq_amountInOffset4_rawCalldataScaling() public {
        // Proves KyberSwap's executor overwriting bytes [4..36] scales maker amount pro rata!
        uint256 signedIn = 9_000 * 1e6; // $9,000 USDC
        uint256 signedOut = 10_000_000; // 0.1 cbBTC ($9,000 oracle)

        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(cbbtc),
            signedTakerAmount: signedIn,
            signedMakerAmount: signedOut,
            signedAlphaFeeMaker: 0,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 2001
        });
        bytes memory sig = _signOrder(order);

        bytes memory rawCalldata = abi.encodeCall(NOC_SafeAdapter.fillKyberRfq, (signedIn, order, sig));

        // Verify byte offset 4 holds signedIn
        uint256 wordAtOffset4;
        assembly {
            wordAtOffset4 := mload(add(add(rawCalldata, 32), 4))
        }
        assertEq(wordAtOffset4, signedIn);

        // Mutate bytes [4..36] to 104% (+4% upward scaling from earlier route hop)
        uint256 actualIn = 9_360 * 1e6;
        assembly {
            mstore(add(add(rawCalldata, 32), 4), actualIn)
        }

        vm.prank(kyberExecutor);
        (bool ok, bytes memory ret) = address(adapter).call(rawCalldata);
        assertTrue(ok);
        uint256 delivered = abi.decode(ret, (uint256));

        // 0.1 cbBTC * 1.04 = 0.104 cbBTC
        assertEq(delivered, 10_400_000);
        assertEq(cbbtc.balanceOf(userRecipient), 10_400_000);
        assertEq(usdc.balanceOf(address(adapter)), 0);
        assertEq(cbbtc.balanceOf(address(adapter)), 0);
    }

    function test_kyberRfq_issuer80PctPositiveSurplusSplit() public {
        // Client Safe enables 80% positive-surplus split to NOC Labs (Issuer Track)
        vm.prank(address(safe));
        adapter.setRiskAndFeeParams(MAX_DEV_BPS, 0, 8_000, feeRecipient, address(seqFeed), 3600);

        // Safe sells 100,000 WMON ($1,000 oracle) for $1,010 USDC (+$10 positive spread)
        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(wmon),
            signedTakerAmount: 1_010 * 1e6,
            signedMakerAmount: 100_000 * 1e18,
            signedAlphaFeeMaker: 0,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 3001
        });
        bytes memory sig = _signOrder(order);

        uint256 safeUsdcBefore = usdc.balanceOf(address(safe));

        vm.prank(kyberExecutor);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);

        // NOC Labs receives 80% of $10 surplus = $8.00 USDC atomically
        assertEq(usdc.balanceOf(feeRecipient), 8 * 1e6);
        // Client Safe retains $1,000 oracle fair value + $2.00 (20% spread) = $1,002.00 USDC
        assertEq(usdc.balanceOf(address(safe)) - safeUsdcBefore, 1_002 * 1e6);
    }

    function test_kyberRfq_noSurplusFeeWhenBelowOracle() public {
        vm.prank(address(safe));
        adapter.setRiskAndFeeParams(MAX_DEV_BPS, 0, 8_000, feeRecipient, address(seqFeed), 3600);

        // Fill at $998 for $1,000 WMON (-20 bps, within 50 bps maxDeviation) -> $0 fee to NOC!
        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(wmon),
            signedTakerAmount: 998 * 1e6,
            signedMakerAmount: 100_000 * 1e18,
            signedAlphaFeeMaker: 0,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 3002
        });

        bytes memory sig = _signOrder(order);
        vm.prank(kyberExecutor);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);

        assertEq(usdc.balanceOf(feeRecipient), 0);
    }

    function test_kyberRfq_curatorFlatFee2Bps() public {
        vm.prank(address(safe));
        adapter.setRiskAndFeeParams(MAX_DEV_BPS, 2, 0, feeRecipient, address(seqFeed), 3600);

        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(weth),
            signedTakerAmount: 30_000 * 1e6,
            signedMakerAmount: 10 * 1e18,
            signedAlphaFeeMaker: 0,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 3003
        });

        bytes memory sig = _signOrder(order);
        vm.prank(kyberExecutor);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);

        // 2 bps of $30,000 = $6.00 USDC
        assertEq(usdc.balanceOf(feeRecipient), 6 * 1e6);
    }

    function test_atomicRfq_uniswapX_fill_and_zeroAllowance() public {
        // Sell 2 WETH ($6,000) via whitelisted MockAtomicSettler for $6,005 USDC
        bytes memory data = abi.encodeCall(
            MockAtomicSettler.settleSwap,
            (address(weth), 2 * 1e18, address(usdc), 6_005 * 1e6)
        );

        uint256 safeUsdcBefore = usdc.balanceOf(address(safe));

        vm.prank(operator);
        uint256 netReceived = adapter.executeAtomicRfq(address(usdc), address(weth), 2 * 1e18, address(settler), data);

        assertEq(netReceived, 6_005 * 1e6);
        assertEq(usdc.balanceOf(address(safe)), safeUsdcBefore + 6_005 * 1e6);
        // Zero residual allowance & zero custody
        assertEq(weth.allowance(address(adapter), address(settler)), 0);
        assertEq(weth.balanceOf(address(adapter)), 0);
        assertEq(usdc.balanceOf(address(adapter)), 0);
    }

    function test_singleSidedOnboarding_100PctTokenToTwoSided() public {
        // Fresh client Safe funded with 100% WMON ($0 USDC!)
        MockSafe freshSafe = new MockSafe();
        NOC_SafeAdapter freshAdapter = new NOC_SafeAdapter(
            address(freshSafe), operator, feeRecipient, alphaFeeRecipient, MAX_DEV_BPS, address(0), 0
        );
        freshSafe.enableModule(address(freshAdapter));

        vm.startPrank(address(freshSafe));
        freshAdapter.setRfqSender(kyberExecutor, true);
        freshAdapter.setTokenConfig(address(usdc), address(usdcFeed), 6, MAX_STALE, 0, true);
        freshAdapter.setTokenConfig(address(wmon), address(wmonFeed), 18, MAX_STALE, 0, true);
        vm.stopPrank();

        wmon.mint(address(freshSafe), 1_000_000 * 1e18); // $10,000 WMON, $0 USDC
        vm.prank(kyberExecutor);
        usdc.approve(address(freshAdapter), type(uint256).max);
        vm.prank(kyberExecutor);
        wmon.approve(address(freshAdapter), type(uint256).max);

        // Step 1: Sell $5,000 WMON -> Safe acquires $5,005 USDC
        NOC_SafeAdapter.KyberRfqOrder memory sellWmon = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(wmon),
            signedTakerAmount: 5_005 * 1e6,
            signedMakerAmount: 500_000 * 1e18,
            signedAlphaFeeMaker: 0,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 1
        });
        bytes32 d1 = freshAdapter.hashKyberOrder(sellWmon);
        (uint8 v1, bytes32 r1, bytes32 s1) = vm.sign(operatorPk, d1);
        vm.prank(kyberExecutor);
        freshAdapter.fillKyberRfq(sellWmon.signedTakerAmount, sellWmon, abi.encodePacked(r1, s1, v1));

        assertEq(usdc.balanceOf(address(freshSafe)), 5_005 * 1e6);

        // Step 2: Now Safe can immediately quote the reverse direction (buy WMON with its new USDC)!
        NOC_SafeAdapter.KyberRfqOrder memory buyWmon = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(wmon),
            makerAsset: address(usdc),
            signedTakerAmount: 200_000 * 1e18,
            signedMakerAmount: 1_995 * 1e6,
            signedAlphaFeeMaker: 0,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 2
        });
        bytes32 d2 = freshAdapter.hashKyberOrder(buyWmon);
        (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(operatorPk, d2);
        vm.prank(kyberExecutor);
        freshAdapter.fillKyberRfq(buyWmon.signedTakerAmount, buyWmon, abi.encodePacked(r2, s2, v2));

        assertEq(wmon.balanceOf(address(freshSafe)), 700_000 * 1e18);
        assertEq(usdc.balanceOf(address(freshSafe)), 3_010 * 1e6);
    }

    // -------------------------------------------------------------------------
    // 2. Kill-Switches, Governance & Security Invariants
    // -------------------------------------------------------------------------

    function test_1ClickKillSwitch_disableModuleBlocksInstantly() public {
        safe.disableModule(address(adapter));

        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(weth),
            signedTakerAmount: 3_000 * 1e6,
            signedMakerAmount: 1 * 1e18,
            signedAlphaFeeMaker: 0,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 4001
        });
        bytes memory sig = _signOrder(order);

        vm.prank(kyberExecutor);
        vm.expectRevert(NOC_SafeAdapter.SafeModuleCallFailed.selector);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);
    }

    function test_1ClickPause_blocksAllExecution() public {
        vm.prank(address(safe));
        adapter.setPaused(true);

        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(weth),
            signedTakerAmount: 3_000 * 1e6,
            signedMakerAmount: 1 * 1e18,
            signedAlphaFeeMaker: 0,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 4002
        });
        bytes memory sig = _signOrder(order);

        vm.prank(kyberExecutor);
        vm.expectRevert(NOC_SafeAdapter.Paused.selector);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);

        vm.prank(operator);
        vm.expectRevert(NOC_SafeAdapter.Paused.selector);
        adapter.executeAtomicRfq(address(usdc), address(weth), 1e18, address(settler), "");
    }

    function test_operatorCannotModifyAnyGovernanceSetting() public {
        vm.startPrank(operator);
        vm.expectRevert(NOC_SafeAdapter.OnlySafe.selector);
        adapter.setOperator(attacker);

        vm.expectRevert(NOC_SafeAdapter.OnlySafe.selector);
        adapter.setPaused(true);

        vm.expectRevert(NOC_SafeAdapter.OnlySafe.selector);
        adapter.setRfqSender(attacker, true);

        vm.expectRevert(NOC_SafeAdapter.OnlySafe.selector);
        adapter.setSettler(attacker, true);

        vm.expectRevert(NOC_SafeAdapter.OnlySafe.selector);
        adapter.setTokenConfig(address(usdc), address(usdcFeed), 6, MAX_STALE, 0, true);

        vm.expectRevert(NOC_SafeAdapter.OnlySafe.selector);
        adapter.setRiskAndFeeParams(500, 100, 8000, attacker, address(0), 0);

        vm.expectRevert(NOC_SafeAdapter.OnlySafe.selector);
        adapter.setAlphaFeeRecipient(attacker);

        vm.expectRevert(NOC_SafeAdapter.OnlySafe.selector);
        adapter.rescueToken(address(usdc));
        vm.stopPrank();
    }

    function test_revert_usdcFloorInviolable() public {
        // Safe holds $1,000,000 USDC with $500,000 floor -> max spendable = $500,000.
        // Try spending $500,001 USDC to buy WETH -> MUST REVERT FloorBreached!
        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(weth),
            makerAsset: address(usdc),
            signedTakerAmount: 167 * 1e18, // $501,000 WETH
            signedMakerAmount: 500_001 * 1e6,
            signedAlphaFeeMaker: 0,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 5001
        });
        bytes memory sig = _signOrder(order);

        vm.prank(kyberExecutor);
        vm.expectRevert(NOC_SafeAdapter.FloorBreached.selector);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);
    }

    function test_revert_rogueOperatorCannotDrainBelowOracle() public {
        // Compromised operator tries to sell 10 WETH ($30,000) for $29,400 (-200 bps > 50 bps limit)
        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(weth),
            signedTakerAmount: 29_400 * 1e6,
            signedMakerAmount: 10 * 1e18,
            signedAlphaFeeMaker: 0,
            recipient: attacker,
            deadline: block.timestamp + 30,
            nonce: 5002
        });
        bytes memory sig = _signOrder(order);

        vm.prank(kyberExecutor);
        vm.expectRevert(NOC_SafeAdapter.OraclePriceGuardBreached.selector);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);
    }

    function test_revert_staleAndBadOracleAndSequencerGuards() public {
        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(weth),
            signedTakerAmount: 3_000 * 1e6,
            signedMakerAmount: 1 * 1e18,
            signedAlphaFeeMaker: 0,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 6001
        });
        bytes memory sig = _signOrder(order);

        // 1. Stale Chainlink price
        wethFeed.setRound(3_000e8, block.timestamp - 5000, block.timestamp - 4000, 1, 1);
        vm.prank(kyberExecutor);
        vm.expectRevert(NOC_SafeAdapter.StaleOraclePrice.selector);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);

        // 2. Zero / negative price
        wethFeed.setRound(0, block.timestamp, block.timestamp, 1, 1);
        vm.prank(kyberExecutor);
        vm.expectRevert(NOC_SafeAdapter.InvalidOraclePrice.selector);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);

        // Restore valid WETH feed
        wethFeed.setRound(3_000e8, block.timestamp, block.timestamp, 2, 2);

        // 3. L2 Sequencer DOWN
        seqFeed.setRound(1, block.timestamp - 10, block.timestamp, 2, 2);
        vm.prank(kyberExecutor);
        vm.expectRevert(NOC_SafeAdapter.SequencerDown.selector);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);

        // 4. L2 Sequencer UP but still inside 3600s grace period
        seqFeed.setRound(0, block.timestamp - 1800, block.timestamp, 3, 3);
        vm.prank(kyberExecutor);
        vm.expectRevert(NOC_SafeAdapter.GracePeriodNotOver.selector);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);
    }

    function test_revert_replayExpiredBadSigAndScalingBounds() public {
        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(weth),
            signedTakerAmount: 3_000 * 1e6,
            signedMakerAmount: 1 * 1e18,
            signedAlphaFeeMaker: 0,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 7001
        });
        bytes memory sig = _signOrder(order);

        // Scaling out of bounds (121% > 120%)
        vm.prank(kyberExecutor);
        vm.expectRevert(NOC_SafeAdapter.InvalidScalingAmount.selector);
        adapter.fillKyberRfq(3_630 * 1e6, order, sig);

        // Unauthorized sender
        vm.prank(attacker);
        vm.expectRevert(NOC_SafeAdapter.UnauthorizedRfqSender.selector);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);

        // Fill once -> OK
        vm.prank(kyberExecutor);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);

        // Replay same nonce -> REVERT
        vm.prank(kyberExecutor);
        vm.expectRevert(NOC_SafeAdapter.NonceAlreadyUsed.selector);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);

        // Expired order
        order.nonce = 7002;
        order.deadline = block.timestamp - 1;
        bytes memory expiredSig = _signOrder(order);
        vm.prank(kyberExecutor);
        vm.expectRevert(NOC_SafeAdapter.OrderExpired.selector);
        adapter.fillKyberRfq(order.signedTakerAmount, order, expiredSig);
    }

    function test_revert_reentrancyAttackBlocked() public {
        settler.setReenter(adapter, true);
        bytes memory data = abi.encodeCall(
            MockAtomicSettler.settleSwap,
            (address(weth), 1 * 1e18, address(usdc), 3_005 * 1e6)
        );

        vm.prank(operator);
        vm.expectRevert(NOC_SafeAdapter.SettlerCallFailed.selector);
        adapter.executeAtomicRfq(address(usdc), address(weth), 1 * 1e18, address(settler), data);
    }

    function test_revert_feeOnTransferShortfallCaughtByOracleGuard() public {
        // 2% transfer tax token (200 bps > 50 bps maxDeviation) must revert even if nominal quote = fair value!
        FeeOnTransferToken taxUsd = new FeeOnTransferToken(200);
        taxUsd.mint(kyberExecutor, 100_000 * 1e6);
        vm.prank(kyberExecutor);
        taxUsd.approve(address(adapter), type(uint256).max);

        vm.prank(address(safe));
        adapter.setTokenConfig(address(taxUsd), address(usdcFeed), 6, MAX_STALE, 0, true);

        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(taxUsd),
            makerAsset: address(weth),
            signedTakerAmount: 3_000 * 1e6,
            signedMakerAmount: 1 * 1e18,
            signedAlphaFeeMaker: 0,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 8001
        });
        bytes memory sig = _signOrder(order);

        vm.prank(kyberExecutor);
        vm.expectRevert(NOC_SafeAdapter.OraclePriceGuardBreached.selector);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);
    }

    function test_revert_hardCapsEnforcedEvenBySafe() public {
        vm.startPrank(address(safe));
        vm.expectRevert(NOC_SafeAdapter.InvalidConfig.selector);
        adapter.setRiskAndFeeParams(501, 0, 0, feeRecipient, address(0), 0);

        vm.expectRevert(NOC_SafeAdapter.InvalidConfig.selector);
        adapter.setRiskAndFeeParams(50, 101, 0, feeRecipient, address(0), 0);

        vm.expectRevert(NOC_SafeAdapter.InvalidConfig.selector);
        adapter.setRiskAndFeeParams(50, 0, 8001, feeRecipient, address(0), 0);
        vm.stopPrank();
    }

    function test_rescueDustAlwaysReturnsToSafe() public {
        usdc.mint(address(adapter), 123 * 1e6);
        uint256 before = usdc.balanceOf(address(safe));

        vm.prank(address(safe));
        adapter.rescueToken(address(usdc));

        assertEq(usdc.balanceOf(address(adapter)), 0);
        assertEq(usdc.balanceOf(address(safe)), before + 123 * 1e6);
    }

    // -------------------------------------------------------------------------
    // 3. Fuzz Tests (1,000+ Runs — Oracle, Floor, Multi-Decimal & Custody)
    // -------------------------------------------------------------------------

    function testFuzz_kyberRfq_neverBreachesFloorOrOracleOrCustody(
        uint256 makerEthWei,
        uint16 scaleBps,
        int16 spreadBps
    ) public {
        // Bound realistic swap sizes: 0.01 WETH -> 50 WETH
        makerEthWei = bound(makerEthWei, 1e16, 50e18);
        // KyberSwap scaling range: 80% -> 120%
        scaleBps = uint16(bound(scaleBps, 8_000, 12_000));
        // Spread relative to oracle: -45 bps (within 50 bps guard) to +300 bps profit
        spreadBps = int16(bound(spreadBps, -45, 300));

        // Fair USDC value of makerEthWei at $3,000/WETH
        uint256 fairUsdc = (makerEthWei * 3_000) / 1e12;
        uint256 signedTakerUsdc = (fairUsdc * uint256(int256(10_000) + int256(spreadBps))) / 10_000;
        if (signedTakerUsdc == 0) return;

        uint256 actualTakerUsdc = (signedTakerUsdc * scaleBps) / 10_000;
        if (actualTakerUsdc == 0) return;

        // Enable 80% positive-surplus split
        vm.prank(address(safe));
        adapter.setRiskAndFeeParams(MAX_DEV_BPS, 0, 8_000, feeRecipient, address(seqFeed), 3600);

        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(weth),
            signedTakerAmount: signedTakerUsdc,
            signedMakerAmount: makerEthWei,
            signedAlphaFeeMaker: 0,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: uint256(keccak256(abi.encode(makerEthWei, scaleBps, spreadBps)))
        });
        bytes memory sig = _signOrder(order);

        uint256 safeUsdcBefore = usdc.balanceOf(address(safe));
        uint256 safeWethBefore = weth.balanceOf(address(safe));

        vm.prank(kyberExecutor);
        uint256 delivered = adapter.fillKyberRfq(actualTakerUsdc, order, sig);

        // Invariant 1: Zero custody before & after
        assertEq(usdc.balanceOf(address(adapter)), 0);
        assertEq(weth.balanceOf(address(adapter)), 0);

        // Invariant 2: Exact Safe WETH deduction & no DelegateCall
        assertEq(safeWethBefore - weth.balanceOf(address(safe)), delivered);
        assertFalse(safe.delegateCallAttempted());

        // Invariant 3: Net USDC gained by Safe >= (fairValue * (10000 - 50) / 10000)
        uint256 netUsdcGained = usdc.balanceOf(address(safe)) - safeUsdcBefore;
        uint256 deliveredFairUsdc = (delivered * 3_000) / 1e12;
        assertGe(netUsdcGained * 10_000 + 10_000, deliveredFairUsdc * (10_000 - MAX_DEV_BPS));
    }

    function testFuzz_multiDecimal_cbBTC8_to_USDC6_exactBounds(uint256 sats, uint256 btcPriceWhole) public {
        sats = bound(sats, 10_000, 4 * 1e8); // 0.0001 -> 4 cbBTC
        btcPriceWhole = bound(btcPriceWhole, 10_000, 500_000); // $10k -> $500k BTC

        cbbtcFeed.setRound(int256(btcPriceWhole * 1e8), block.timestamp, block.timestamp, 10, 10);

        // Fair USDC (6 decimals) = sats (8d) * price / 1e2
        uint256 fairUsdc = (sats * btcPriceWhole) / 100;
        // Quote +10 bps positive spread
        uint256 quotedUsdc = (fairUsdc * 10_010) / 10_000 + 1;

        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(cbbtc),
            signedTakerAmount: quotedUsdc,
            signedMakerAmount: sats,
            signedAlphaFeeMaker: 0,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: uint256(keccak256(abi.encode(sats, btcPriceWhole)))
        });

        bytes memory sig = _signOrder(order);
        usdc.mint(kyberExecutor, quotedUsdc);
        vm.prank(kyberExecutor);
        uint256 delivered = adapter.fillKyberRfq(quotedUsdc, order, sig);

        assertEq(delivered, sats);
        assertEq(cbbtc.balanceOf(address(adapter)), 0);
        assertEq(usdc.balanceOf(address(adapter)), 0);
    }

    // -------------------------------------------------------------------------
    // 4. V1.1 3-Wallet Atomic Escrow (Safe + Profit Fee + Kyber AlphaFee Escrow)
    // -------------------------------------------------------------------------

    function test_kyberRfq_v11_3WalletEscrow_70_30_withProRataScaling() public {
        // 70% Safe / 30% NOC Labs profit split (`surplusShareBps = 3_000`)
        vm.prank(address(safe));
        adapter.setRiskAndFeeParams(MAX_DEV_BPS, 0, 3_000, feeRecipient, address(seqFeed), 3600);

        // User sells 10,000 USDC -> Safe sells $9,954 worth of WMON (995,400 WMON @ $0.01)
        //   - Trader receives $9,952.80 worth of WMON (995,280 WMON)
        //   - KyberSwap alpha_fee = $1.20 worth of WMON (120 WMON) -> segregated into `alphaFeeRecipient`!
        //   - Pure net spread = $10,000 - $9,954 = $46.00 -> 30% ($13.80) to `feeRecipient`, 70% ($32.20) kept in `safe`!
        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(wmon),
            signedTakerAmount: 10_000 * 1e6,
            signedMakerAmount: 995_280 * 1e18,
            signedAlphaFeeMaker: 120 * 1e18,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 9001
        });
        bytes memory sig = _signOrder(order);

        uint256 safeUsdcBefore = usdc.balanceOf(address(safe));
        uint256 safeWmonBefore = wmon.balanceOf(address(safe));

        // Execute with +10% upward KyberSwap scaling (`11,000 USDC`)
        uint256 actualIn = 11_000 * 1e6;
        vm.prank(kyberExecutor);
        uint256 delivered = adapter.fillKyberRfq(actualIn, order, sig);

        // 1. Trader receives exactly 110% * 995,280 = 1,094,808 WMON
        assertEq(delivered, 1_094_808 * 1e18);
        assertEq(wmon.balanceOf(userRecipient), 1_094_808 * 1e18);

        // 2. Wallet #3 (`alphaFeeRecipient`) receives 100% exact scaled alphaFee: 110% * 120 = 132 WMON ($1.32)
        assertEq(wmon.balanceOf(alphaFeeRecipient), 132 * 1e18);

        // 3. Total WMON spent by Safe = 1,094,940 WMON ($10,949.40) -> pure surplus = $11,000 - $10,949.40 = $50.60
        assertEq(safeWmonBefore - wmon.balanceOf(address(safe)), 1_094_940 * 1e18);

        // 4. Wallet #2 (`feeRecipient`) receives 30% of pure $50.60 surplus = $15.18 USDC (zero double-counting!)
        assertEq(usdc.balanceOf(feeRecipient), 15_180_000);

        // 5. Wallet #1 (`safe`) retains $11,000 - $15.18 = $10,984.82 USDC (+$35.42 pure profit = 70% of $50.60!)
        assertEq(usdc.balanceOf(address(safe)) - safeUsdcBefore, 10_984_820_000);

        // 6. Zero-custody invariant on adapter
        assertEq(usdc.balanceOf(address(adapter)), 0);
        assertEq(wmon.balanceOf(address(adapter)), 0);
    }

    function test_revert_rogueAlphaFeeDrainBlockedByChainlinkGuard() public {
        // Compromised operator tries to sneak $500 of WMON into `alphaFeeRecipient` on a $10,000 swap (> 50 bps guard!)
        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(wmon),
            signedTakerAmount: 10_000 * 1e6,
            signedMakerAmount: 990_000 * 1e18, // $9,900 to user
            signedAlphaFeeMaker: 50_000 * 1e18, // $500 rogue alpha fee -> total out $10,400 (-400 bps vs $10,000 in!)
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 9002
        });
        bytes memory sig = _signOrder(order);

        vm.prank(kyberExecutor);
        vm.expectRevert(NOC_SafeAdapter.OraclePriceGuardBreached.selector);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);
    }

    function test_revert_alphaFeeWithoutEscrowWalletFailsClosed() public {
        vm.prank(address(safe));
        adapter.setAlphaFeeRecipient(address(0));

        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(wmon),
            signedTakerAmount: 10_000 * 1e6,
            signedMakerAmount: 995_000 * 1e18,
            signedAlphaFeeMaker: 100 * 1e18,
            recipient: userRecipient,
            deadline: block.timestamp + 30,
            nonce: 9003
        });
        bytes memory sig = _signOrder(order);

        vm.prank(kyberExecutor);
        vm.expectRevert(NOC_SafeAdapter.ZeroAddress.selector);
        adapter.fillKyberRfq(order.signedTakerAmount, order, sig);
    }

    // -------------------------------------------------------------------------
    // 5. V1.2 Universal Multi-Venue Settlement Tests
    //    (UniswapX Direct Fill, LI.FI OIF Batch, CoW Swap, 0x AllowanceHolder, Arc Memo)
    // -------------------------------------------------------------------------

    function test_v12_uniswapX_directFill_reactorExecute() public {
        MockUniswapXReactor reactor = new MockUniswapXReactor();
        address swapper = makeAddr("uniswapXSwapper");

        vm.prank(address(safe));
        adapter.setSettler(address(reactor), true);

        // Swapper sells 6,010 USDC for 2 WETH ($6,000 oracle, +$10 spread)
        usdc.mint(swapper, 6_010 * 1e6);
        vm.prank(swapper);
        usdc.approve(address(reactor), 6_010 * 1e6);

        bytes memory data = abi.encodeCall(
            MockUniswapXReactor.execute,
            (swapper, address(usdc), 6_010 * 1e6, address(weth), 2 * 1e18, swapper)
        );

        uint256 safeUsdcBefore = usdc.balanceOf(address(safe));

        vm.prank(operator);
        uint256 netReceived = adapter.executeAtomicRfq(address(usdc), address(weth), 2 * 1e18, address(reactor), data);

        assertEq(netReceived, 6_010 * 1e6);
        assertEq(weth.balanceOf(swapper), 2 * 1e18);
        assertEq(usdc.balanceOf(address(safe)), safeUsdcBefore + 6_010 * 1e6);
        assertEq(weth.allowance(address(adapter), address(reactor)), 0);
        assertEq(weth.balanceOf(address(adapter)), 0);
        assertEq(usdc.balanceOf(address(adapter)), 0);
    }

    function test_v12_lifiOif_sameChainAtomicBatch_outputAndInputSettler() public {
        MockLiFiOutputSettler outSettler = new MockLiFiOutputSettler();
        MockLiFiInputSettler inSettler = new MockLiFiInputSettler(outSettler);

        vm.startPrank(address(safe));
        adapter.setSettler(address(outSettler), true);
        adapter.setSettler(address(inSettler), true);
        adapter.setRiskAndFeeParams(MAX_DEV_BPS, 0, 3_000, feeRecipient, address(seqFeed), 3600);
        vm.stopPrank();

        // Escrow holds 9,030 USDC for a same-chain LI.FI intent requesting 3 WETH ($9,000 oracle, +$30 spread)
        usdc.mint(address(inSettler), 9_030 * 1e6);
        bytes32 orderId = keccak256("lifi-oif-order-2047");

        NOC_SafeAdapter.BatchStep[] memory steps = new NOC_SafeAdapter.BatchStep[](2);
        steps[0] = NOC_SafeAdapter.BatchStep({
            target: address(outSettler),
            callData: abi.encodeCall(MockLiFiOutputSettler.fill, (orderId, address(weth), 3 * 1e18, userRecipient))
        });
        steps[1] = NOC_SafeAdapter.BatchStep({
            target: address(inSettler),
            callData: abi.encodeCall(
                MockLiFiInputSettler.finalise,
                (orderId, address(usdc), 9_030 * 1e6, address(adapter))
            )
        });

        uint256 safeUsdcBefore = usdc.balanceOf(address(safe));

        vm.prank(operator);
        uint256 netReceived = adapter.executeAtomicBatchRfq(
            address(usdc),
            address(weth),
            3 * 1e18,
            address(outSettler),
            steps
        );

        // User received 3 WETH, NOC Labs received 30% of $30 surplus ($9), Safe kept $9,021 (+$21)
        assertEq(weth.balanceOf(userRecipient), 3 * 1e18);
        assertEq(usdc.balanceOf(feeRecipient), 9 * 1e6);
        assertEq(netReceived, 9_021 * 1e6);
        assertEq(usdc.balanceOf(address(safe)) - safeUsdcBefore, 9_021 * 1e6);
        assertEq(weth.allowance(address(adapter), address(outSettler)), 0);
        assertEq(weth.balanceOf(address(adapter)), 0);
        assertEq(usdc.balanceOf(address(adapter)), 0);
    }

    function test_v12_zeroEx_decoupledAllowanceHolderBatch() public {
        MockAllowanceHolder allowanceHolder = new MockAllowanceHolder();
        MockZeroExSettler zeroExSettler = new MockZeroExSettler(allowanceHolder);
        allowanceHolder.authorize(address(zeroExSettler));

        vm.startPrank(address(safe));
        adapter.setSettler(address(allowanceHolder), true);
        adapter.setSettler(address(zeroExSettler), true);
        vm.stopPrank();

        usdc.mint(address(zeroExSettler), 3_015 * 1e6);

        NOC_SafeAdapter.BatchStep[] memory steps = new NOC_SafeAdapter.BatchStep[](1);
        steps[0] = NOC_SafeAdapter.BatchStep({
            target: address(zeroExSettler),
            callData: abi.encodeCall(
                MockZeroExSettler.execute,
                (address(weth), 1 * 1e18, address(usdc), 3_015 * 1e6, userRecipient)
            )
        });

        uint256 safeUsdcBefore = usdc.balanceOf(address(safe));

        // Approval goes to `allowanceHolder`, call goes to `zeroExSettler`!
        vm.prank(operator);
        uint256 netReceived = adapter.executeAtomicBatchRfq(
            address(usdc),
            address(weth),
            1 * 1e18,
            address(allowanceHolder),
            steps
        );

        assertEq(netReceived, 3_015 * 1e6);
        assertEq(weth.balanceOf(userRecipient), 1 * 1e18);
        assertEq(usdc.balanceOf(address(safe)) - safeUsdcBefore, 3_015 * 1e6);
        assertEq(weth.allowance(address(adapter), address(allowanceHolder)), 0);
        assertEq(weth.balanceOf(address(adapter)), 0);
        assertEq(usdc.balanceOf(address(adapter)), 0);
    }

    function test_v12_cowSwap_gpv2Settlement_midInteraction() public {
        MockCoWGPv2Settlement gpv2 = new MockCoWGPv2Settlement();
        address cowUser = makeAddr("cowTrader");

        vm.prank(address(safe));
        adapter.setRfqSender(address(gpv2), true);

        usdc.mint(cowUser, 6_020 * 1e6);
        vm.prank(cowUser);
        usdc.approve(address(gpv2), 6_020 * 1e6);

        // Recipient is GPv2Settlement so CoW can settle the batch atomically
        NOC_SafeAdapter.KyberRfqOrder memory order = NOC_SafeAdapter.KyberRfqOrder({
            takerAsset: address(usdc),
            makerAsset: address(weth),
            signedTakerAmount: 6_020 * 1e6,
            signedMakerAmount: 2 * 1e18,
            signedAlphaFeeMaker: 0,
            recipient: address(gpv2),
            deadline: block.timestamp + 30,
            nonce: 9101
        });
        bytes memory sig = _signOrder(order);

        uint256 safeUsdcBefore = usdc.balanceOf(address(safe));
        gpv2.settleWithMidInteraction(adapter, cowUser, 6_020 * 1e6, order, sig);

        assertEq(weth.balanceOf(cowUser), 2 * 1e18);
        assertEq(usdc.balanceOf(address(safe)) - safeUsdcBefore, 6_020 * 1e6);
        assertEq(weth.balanceOf(address(adapter)), 0);
        assertEq(usdc.balanceOf(address(adapter)), 0);
    }

    function test_v12_arc_transactionMemo_atomicReconciliationBatch() public {
        MockArcMemo arcMemo = new MockArcMemo();

        vm.prank(address(safe));
        adapter.setSettler(address(arcMemo), true);

        bytes32 memoId = keccak256("ARC-FX-INV-2026-001");
        bytes memory memoPayload = bytes("NOC_RFQ|USDC_WETH|SAFE_TREASURY");

        NOC_SafeAdapter.BatchStep[] memory steps = new NOC_SafeAdapter.BatchStep[](2);
        steps[0] = NOC_SafeAdapter.BatchStep({
            target: address(settler),
            callData: abi.encodeCall(
                MockAtomicSettler.settleSwap,
                (address(weth), 1 * 1e18, address(usdc), 3_010 * 1e6)
            )
        });
        steps[1] = NOC_SafeAdapter.BatchStep({
            target: address(arcMemo),
            callData: abi.encodeCall(MockArcMemo.emitMemo, (memoId, memoPayload))
        });

        vm.prank(operator);
        uint256 netReceived = adapter.executeAtomicBatchRfq(
            address(usdc),
            address(weth),
            1 * 1e18,
            address(settler),
            steps
        );

        assertEq(netReceived, 3_010 * 1e6);
        assertEq(arcMemo.lastMemoId(), memoId);
        assertEq(arcMemo.lastMemoData(), memoPayload);
        assertEq(weth.allowance(address(adapter), address(settler)), 0);
    }

    function test_v12_revert_batchSecurityGuards() public {
        NOC_SafeAdapter.BatchStep[] memory emptySteps = new NOC_SafeAdapter.BatchStep[](0);

        // 1. Empty batch
        vm.prank(operator);
        vm.expectRevert(NOC_SafeAdapter.InvalidConfig.selector);
        adapter.executeAtomicBatchRfq(address(usdc), address(weth), 1e18, address(settler), emptySteps);

        // 2. Unauthorized approvalSpender
        NOC_SafeAdapter.BatchStep[] memory s1 = new NOC_SafeAdapter.BatchStep[](1);
        s1[0] = NOC_SafeAdapter.BatchStep({target: address(settler), callData: ""});

        vm.prank(operator);
        vm.expectRevert(NOC_SafeAdapter.UnauthorizedSettler.selector);
        adapter.executeAtomicBatchRfq(address(usdc), address(weth), 1e18, attacker, s1);

        // 3. Unauthorized second target in batch (e.g. rogue InputSettler)
        NOC_SafeAdapter.BatchStep[] memory s2 = new NOC_SafeAdapter.BatchStep[](2);
        s2[0] = NOC_SafeAdapter.BatchStep({target: address(settler), callData: ""});
        s2[1] = NOC_SafeAdapter.BatchStep({target: attacker, callData: ""});

        vm.prank(operator);
        vm.expectRevert(NOC_SafeAdapter.UnauthorizedSettler.selector);
        adapter.executeAtomicBatchRfq(address(usdc), address(weth), 1e18, address(settler), s2);

        // 4. Exceeds MAX_BATCH_STEPS (9 > 8)
        NOC_SafeAdapter.BatchStep[] memory s9 = new NOC_SafeAdapter.BatchStep[](9);
        for (uint256 i = 0; i < 9; i++) {
            s9[i] = NOC_SafeAdapter.BatchStep({target: address(settler), callData: ""});
        }
        vm.prank(operator);
        vm.expectRevert(NOC_SafeAdapter.InvalidConfig.selector);
        adapter.executeAtomicBatchRfq(address(usdc), address(weth), 1e18, address(settler), s9);
    }
}
