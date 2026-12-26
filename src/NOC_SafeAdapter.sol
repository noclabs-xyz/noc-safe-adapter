// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Minimal Safe Smart Account module interface (Operation.Call = 0 ONLY).
interface ISafe {
    enum Operation {
        Call,
        DelegateCall
    }

    function execTransactionFromModule(
        address to,
        uint256 value,
        bytes calldata data,
        Operation operation
    ) external returns (bool success);
}

/// @notice Minimal Chainlink AggregatorV3 interface (Price Feeds & L2 Sequencer Uptime Feeds).
interface AggregatorV3Interface {
    function decimals() external view returns (uint8);

    function latestRoundData()
        external
        view
        returns (
            uint80 roundId,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        );
}

/// @title NOC_SafeAdapter (V1.2 — Universal Multi-Venue Atomic Settlement & 3-Wallet Escrow)
/// @author NOC Labs (https://noclabs.xyz)
/// @notice Non-custodial, zero-deposit Safe Module enabling sub-2ms Spot RFQ market making
///         directly from a client-owned Gnosis Safe across KyberSwap PMM, UniswapX, LI.FI OIF,
///         CoW Swap (GPv2Settlement), 0x RFQ (AllowanceHolder), 1inch LOP, Bebop, and Arc StableFX.
/// @dev Security guarantees:
///      1. Zero custody: this contract never holds client funds (0 balance before & after every fill).
///      2. Strictly Operation.Call (0): NEVER executes DelegateCall on the client Safe.
///      3. Strict governance split: ONLY `safe` (`onlySafe`) can configure tokens, oracles, floors,
///         fees, alphaFeeRecipient, settlers, RFQ senders, operator, or pause. Client retains 1-click `disableModule()`.
///      4. On-chain Chainlink USD oracle bounds + optional L2 Sequencer uptime check (Base/Arbitrum),
///         strictly enforced on the FINAL Safe balance AFTER recipient payout, alphaFee escrow, and surplus fee.
///      5. Non-breachable per-token minimum balance floors enforced directly on `safe`.
///      6. Native KyberSwap PMM amount scaling (`amountInOffset = 4`, first arg = `actualTakerAmount`)
///         with exact pro-rata `signedAlphaFeeMaker` segregation to `alphaFeeRecipient`.
///      7. Universal multi-step atomic batch settlement (`executeAtomicBatchRfq`) supporting decoupled
///         approval spenders (0x AllowanceHolder, Permit2, CoW VaultRelayer) and two-contract intent
///         flows (LI.FI OIF OutputSettler + InputSettler, Arc StableFX + Memo).
contract NOC_SafeAdapter is EIP712, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // -------------------------------------------------------------------------
    // Constants (Hard-Capped On-Chain Safety Bounds)
    // -------------------------------------------------------------------------

    uint256 public constant BPS_DENOM = 10_000;
    uint16 public constant MAX_DEVIATION_BPS = 500; // 5.00% absolute max oracle slippage tolerance
    uint16 public constant MAX_FLAT_FEE_BPS = 100; // 1.00% absolute max flat execution fee
    uint16 public constant MAX_SURPLUS_SHARE_BPS = 8_000; // 80.00% max share of positive surplus above oracle
    uint256 public constant MIN_SCALE_BPS = 8_000; // 80% min KyberSwap amount scaling
    uint256 public constant MAX_SCALE_BPS = 12_000; // 120% max KyberSwap amount scaling
    uint256 public constant MAX_BATCH_STEPS = 8; // Max atomic calls in executeAtomicBatchRfq

    bytes32 public constant KYBER_ORDER_TYPEHASH = keccak256(
        "KyberRfqOrder(address takerAsset,address makerAsset,uint256 signedTakerAmount,uint256 signedMakerAmount,uint256 signedAlphaFeeMaker,address recipient,uint256 deadline,uint256 nonce)"
    );

    // -------------------------------------------------------------------------
    // Types
    // -------------------------------------------------------------------------

    struct TokenConfig {
        address priceFeed; // Chainlink Token/USD AggregatorV3 feed
        uint8 tokenDecimals; // ERC-20 decimals (<= 18)
        uint8 feedDecimals; // Chainlink feed decimals (<= 18)
        uint32 maxStaleSecs; // Max age of Chainlink answer in seconds
        bool enabled; // Explicitly enabled by client Safe
        uint256 minFloor; // Non-breachable minimum token balance kept in client Safe
    }

    struct KyberRfqOrder {
        address takerAsset;
        address makerAsset;
        uint256 signedTakerAmount;
        uint256 signedMakerAmount;
        uint256 signedAlphaFeeMaker;
        address recipient;
        uint256 deadline;
        uint256 nonce;
    }

    struct BatchStep {
        address target;
        bytes callData;
    }

    // -------------------------------------------------------------------------
    // Immutable & Governance State (Controlled Exclusively by Client Safe)
    // -------------------------------------------------------------------------

    address public immutable safe;

    address public operator; // NOC Labs quoting signer / atomic execution caller
    address public feeRecipient; // NOC Labs profit-share receiver (set only by Safe)
    address public alphaFeeRecipient; // Dedicated KyberSwap alpha-fee escrow wallet (set only by Safe)
    address public sequencerUptimeFeed; // Optional Chainlink L2 sequencer feed (address(0) on L1/Monad)

    uint32 public sequencerGracePeriod; // e.g. 3600s on Arbitrum/Base
    uint16 public maxDeviationBps; // Max allowed discount below Chainlink fair value
    uint16 public flatFeeBps; // Optional flat execution fee (bps of taker received)
    uint16 public surplusShareBps; // Optional share of positive surplus strictly above oracle
    bool public paused;

    mapping(address => TokenConfig) public tokenConfigs;
    mapping(address => bool) public approvedRfqSenders; // e.g. KyberSwap Executor 0x8F10...
    mapping(address => bool) public approvedSettlers; // e.g. UniswapX Reactor / LI.FI for atomic fills
    mapping(uint256 => bool) public usedNonces;

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    event KyberRfqFilled(
        uint256 indexed nonce,
        address indexed takerAsset,
        address indexed makerAsset,
        uint256 takerReceivedNet,
        uint256 makerDelivered,
        uint256 alphaFeePaid,
        uint256 feePaid,
        address recipient
    );

    event AtomicRfqFilled(
        address indexed settler,
        address indexed takerAsset,
        address indexed makerAsset,
        uint256 takerReceivedNet,
        uint256 makerSpent,
        uint256 feePaid
    );

    event AtomicBatchRfqFilled(
        address indexed approvalSpender,
        uint256 stepsCount,
        address indexed takerAsset,
        address indexed makerAsset,
        uint256 takerReceivedNet,
        uint256 makerSpent,
        uint256 feePaid
    );

    event OperatorUpdated(address indexed oldOperator, address indexed newOperator);
    event PausedUpdated(bool paused);
    event TokenConfigured(
        address indexed token,
        address priceFeed,
        uint32 maxStaleSecs,
        uint256 minFloor,
        bool enabled
    );
    event RiskAndFeeUpdated(
        uint16 maxDeviationBps,
        uint16 flatFeeBps,
        uint16 surplusShareBps,
        address feeRecipient,
        address sequencerUptimeFeed,
        uint32 gracePeriod
    );
    event RfqSenderUpdated(address indexed sender, bool allowed);
    event SettlerUpdated(address indexed settler, bool allowed);
    event AlphaFeeRecipientUpdated(address indexed oldRecipient, address indexed newRecipient);
    event DustRescuedToSafe(address indexed token, uint256 amount);

    // -------------------------------------------------------------------------
    // Errors
    // -------------------------------------------------------------------------

    error OnlySafe();
    error OnlyOperator();
    error UnauthorizedRfqSender();
    error UnauthorizedSettler();
    error Paused();
    error ZeroAddress();
    error InvalidConfig();
    error IdenticalTokens();
    error TokenNotEnabled(address token);
    error InvalidRecipient();
    error OrderExpired();
    error NonceAlreadyUsed();
    error InvalidScalingAmount();
    error InvalidSignature();
    error SequencerDown();
    error GracePeriodNotOver();
    error InvalidOraclePrice();
    error StaleOraclePrice();
    error FloorBreached();
    error OraclePriceGuardBreached();
    error SafeModuleCallFailed();
    error SafeTransferShortfall();
    error SettlerCallFailed();
    error ZeroFillAmount();

    // -------------------------------------------------------------------------
    // Modifiers
    // -------------------------------------------------------------------------

    modifier onlySafe() {
        if (msg.sender != safe) revert OnlySafe();
        _;
    }

    modifier onlyOperator() {
        if (msg.sender != operator || operator == address(0)) revert OnlyOperator();
        _;
    }

    modifier whenNotPaused() {
        if (paused) revert Paused();
        _;
    }

    // -------------------------------------------------------------------------
    // Constructor
    // -------------------------------------------------------------------------

    /// @param _safe Client-owned Gnosis Safe address (immutable).
    /// @param _operator Initial NOC Labs quoting/execution operator address.
    /// @param _feeRecipient Initial fee recipient (can be address(0) if fees disabled).
    /// @param _alphaFeeRecipient Dedicated KyberSwap alpha-fee escrow wallet (can be address(0) until configured).
    /// @param _maxDeviationBps Initial max oracle deviation in bps (<= 500).
    /// @param _sequencerUptimeFeed Optional Chainlink L2 sequencer feed (address(0) on L1/Monad/4663).
    /// @param _sequencerGracePeriod Grace period after sequencer recovery (e.g. 3600s).
    constructor(
        address _safe,
        address _operator,
        address _feeRecipient,
        address _alphaFeeRecipient,
        uint16 _maxDeviationBps,
        address _sequencerUptimeFeed,
        uint32 _sequencerGracePeriod
    ) EIP712("NOC_SafeAdapter", "1") {
        if (_safe == address(0) || _operator == address(0)) revert ZeroAddress();
        if (_maxDeviationBps > MAX_DEVIATION_BPS) revert InvalidConfig();
        if (_feeRecipient == _safe || _feeRecipient == address(this)) revert InvalidConfig();
        if (_alphaFeeRecipient == _safe || _alphaFeeRecipient == address(this)) revert InvalidConfig();

        safe = _safe;
        operator = _operator;
        feeRecipient = _feeRecipient;
        alphaFeeRecipient = _alphaFeeRecipient;
        maxDeviationBps = _maxDeviationBps;
        sequencerUptimeFeed = _sequencerUptimeFeed;
        sequencerGracePeriod = _sequencerGracePeriod;
    }

    // -------------------------------------------------------------------------
    // Execution Path #1: KyberSwap PMM Direct Pull/Push Settlement (3-Wallet)
    // -------------------------------------------------------------------------

    /// @notice Official KyberSwap PMM entrypoint with pro-rata amount & alpha-fee scaling.
    /// @dev `actualTakerAmount` is parameter #1 so KyberSwap `amountInOffset = 4`.
    ///      Zero custody: `takerAsset` flows `rfq_sender -> safe`, `makerAsset` flows `safe -> recipient`
    ///      (plus optional pro-rata `scaledAlphaFeeMaker` `safe -> alphaFeeRecipient`).
    ///      Chainlink USD parity + minFloor are enforced on the FINAL post-all-transfers Safe balance.
    function fillKyberRfq(
        uint256 actualTakerAmount,
        KyberRfqOrder calldata order,
        bytes calldata signature
    ) external nonReentrant whenNotPaused returns (uint256 deliveredMakerAmount) {
        uint256 scaledAlphaFeeMaker;
        (deliveredMakerAmount, scaledAlphaFeeMaker) = _validateAndConsumeKyberOrder(actualTakerAmount, order, signature);
        (uint256 netTakerReceived, uint256 feePaid) =
            _settleKyberOrder(actualTakerAmount, order, deliveredMakerAmount, scaledAlphaFeeMaker);

        emit KyberRfqFilled(
            order.nonce,
            order.takerAsset,
            order.makerAsset,
            netTakerReceived,
            deliveredMakerAmount,
            scaledAlphaFeeMaker,
            feePaid,
            order.recipient
        );
    }

    function _settleKyberOrder(
        uint256 actualTakerAmount,
        KyberRfqOrder calldata order,
        uint256 deliveredMakerAmount,
        uint256 scaledAlphaFeeMaker
    ) internal returns (uint256 netTakerReceived, uint256 feePaid) {
        // Verify both tokens are enabled & L2 sequencer (if configured) is healthy
        _requireEnabledToken(order.takerAsset);
        uint256 minFloorOut = _requireEnabledToken(order.makerAsset).minFloor;
        _checkSequencer();

        // 1 & 2. Pull takerAsset directly into Safe & push makerAsset (+ optional alphaFee escrow) from Safe
        (uint256 safeTakerBefore, uint256 grossTakerReceived, uint256 makerSpent) =
            _transferKyberLegs(actualTakerAmount, order, deliveredMakerAmount, scaledAlphaFeeMaker, minFloorOut);

        // 3. Enforce Chainlink Oracle Guard on FINAL Safe deltas (post-alphaFee) & settle optional profit-share fee
        return _enforceOracleAndSettleFee(
            order.takerAsset,
            order.makerAsset,
            safeTakerBefore,
            grossTakerReceived,
            makerSpent
        );
    }

    function _transferKyberLegs(
        uint256 actualTakerAmount,
        KyberRfqOrder calldata order,
        uint256 deliveredMakerAmount,
        uint256 scaledAlphaFeeMaker,
        uint256 minFloorOut
    ) internal returns (uint256 safeTakerBefore, uint256 grossTakerReceived, uint256 makerSpent) {
        uint256 totalMakerOut = deliveredMakerAmount + scaledAlphaFeeMaker;
        uint256 safeMakerBefore = IERC20(order.makerAsset).balanceOf(safe);
        if (safeMakerBefore < totalMakerOut || safeMakerBefore - totalMakerOut < minFloorOut) {
            revert FloorBreached();
        }
        safeTakerBefore = IERC20(order.takerAsset).balanceOf(safe);

        // Pull takerAsset from KyberSwap executor DIRECTLY into client Safe
        IERC20(order.takerAsset).safeTransferFrom(msg.sender, safe, actualTakerAmount);
        grossTakerReceived = IERC20(order.takerAsset).balanceOf(safe) - safeTakerBefore;
        if (grossTakerReceived == 0) revert ZeroFillAmount();

        // Push makerAsset DIRECTLY from client Safe -> recipient (Operation.Call ONLY)
        _safeTransferOut(order.makerAsset, order.recipient, deliveredMakerAmount);

        // Segregate exact pro-rata KyberSwap alphaFee directly into dedicated escrow wallet (Operation.Call ONLY)
        if (scaledAlphaFeeMaker > 0) {
            address alphaWallet = alphaFeeRecipient;
            if (alphaWallet == address(0)) revert ZeroAddress();
            _safeTransferOut(order.makerAsset, alphaWallet, scaledAlphaFeeMaker);
        }

        // Verify exact Safe post-balances across BOTH legs (protects against silent-false / fee-on-transfer tokens)
        uint256 safeMakerAfter = IERC20(order.makerAsset).balanceOf(safe);
        if (safeMakerAfter < minFloorOut) revert FloorBreached();
        makerSpent = safeMakerBefore - safeMakerAfter;
        if (makerSpent < totalMakerOut) revert SafeTransferShortfall();
    }

    function _validateAndConsumeKyberOrder(
        uint256 actualTakerAmount,
        KyberRfqOrder calldata order,
        bytes calldata signature
    ) internal returns (uint256 deliveredMakerAmount, uint256 scaledAlphaFeeMaker) {
        if (!approvedRfqSenders[msg.sender]) revert UnauthorizedRfqSender();
        if (block.timestamp > order.deadline) revert OrderExpired();
        if (usedNonces[order.nonce]) revert NonceAlreadyUsed();
        if (order.takerAsset == order.makerAsset) revert IdenticalTokens();
        if (order.recipient == address(0) || order.recipient == safe || order.recipient == address(this)) {
            revert InvalidRecipient();
        }
        if (actualTakerAmount == 0 || order.signedTakerAmount == 0 || order.signedMakerAmount == 0) {
            revert InvalidScalingAmount();
        }

        // Enforce safe scaling corridor [80%, 120%] (covers KyberSwap's 95%-105% scaling)
        if (
            actualTakerAmount < Math.mulDiv(order.signedTakerAmount, MIN_SCALE_BPS, BPS_DENOM) ||
            actualTakerAmount > Math.mulDiv(order.signedTakerAmount, MAX_SCALE_BPS, BPS_DENOM)
        ) {
            revert InvalidScalingAmount();
        }

        // Verify EIP-712 operator signature (anti-malleability + domain separation)
        if (operator == address(0)) revert OnlyOperator();
        if (ECDSA.recover(hashKyberOrder(order), signature) != operator) revert InvalidSignature();

        // Mark nonce spent BEFORE external interactions
        usedNonces[order.nonce] = true;

        // Pro-rata amount & alpha-fee scaling rounded DOWN in favor of client Safe
        deliveredMakerAmount = Math.mulDiv(order.signedMakerAmount, actualTakerAmount, order.signedTakerAmount);
        if (deliveredMakerAmount == 0) revert ZeroFillAmount();

        if (order.signedAlphaFeeMaker > 0) {
            scaledAlphaFeeMaker = Math.mulDiv(order.signedAlphaFeeMaker, actualTakerAmount, order.signedTakerAmount);
        }
    }

    // -------------------------------------------------------------------------
    // Execution Path #2: Atomic Settler Fill (UniswapX / LI.FI / Whitelisted Venue)
    // -------------------------------------------------------------------------

    /// @notice Executes an atomic spot RFQ fill through a client-approved settlement contract.
    /// @dev Pulls `amountOut` from `safe` for the single atomic call, resets allowance to 0,
    ///      sweeps all proceeds back into `safe`, and enforces Chainlink + floor guards on net Safe deltas.
    function executeAtomicRfq(
        address takerAsset,
        address makerAsset,
        uint256 amountOut,
        address settler,
        bytes calldata settlerCallData
    ) external nonReentrant whenNotPaused onlyOperator returns (uint256 netTakerReceived) {
        if (!approvedSettlers[settler]) revert UnauthorizedSettler();
        if (takerAsset == makerAsset) revert IdenticalTokens();
        if (amountOut == 0) revert ZeroFillAmount();

        _requireEnabledToken(takerAsset);
        uint256 minFloorOut = _requireEnabledToken(makerAsset).minFloor;
        _checkSequencer();

        (uint256 safeTakerBefore, uint256 grossTakerReceived, uint256 makerSpent) = _runAtomicSettlerLegs(
            takerAsset,
            makerAsset,
            amountOut,
            minFloorOut,
            settler,
            settlerCallData
        );

        uint256 feePaid;
        (netTakerReceived, feePaid) = _enforceOracleAndSettleFee(
            takerAsset,
            makerAsset,
            safeTakerBefore,
            grossTakerReceived,
            makerSpent
        );

        emit AtomicRfqFilled(settler, takerAsset, makerAsset, netTakerReceived, makerSpent, feePaid);
    }

    // -------------------------------------------------------------------------
    // Execution Path #3: Universal Multi-Step Atomic Batch Fill
    //   (LI.FI OIF Same-Chain, 0x AllowanceHolder, 1inch LOP, CoW, Arc Memo)
    // -------------------------------------------------------------------------

    /// @notice Executes an atomic multi-step spot RFQ fill across client-approved settlement contracts.
    /// @dev Supports venues where the ERC-20 approval spender differs from the call target
    ///      (e.g. 0x AllowanceHolder, Permit2, CoW VaultRelayer) and two-contract intent flows
    ///      (e.g. LI.FI OIF OutputSettlerSimple.fill + InputSettler.finalise, Arc StableFX + Memo).
    ///      Every `steps[i].target` and any non-zero `approvalSpender` MUST be whitelisted in `approvedSettlers`.
    function executeAtomicBatchRfq(
        address takerAsset,
        address makerAsset,
        uint256 amountOut,
        address approvalSpender,
        BatchStep[] calldata steps
    ) external nonReentrant whenNotPaused onlyOperator returns (uint256 netTakerReceived) {
        uint256 len = steps.length;
        if (len == 0 || len > MAX_BATCH_STEPS) revert InvalidConfig();
        if (takerAsset == makerAsset) revert IdenticalTokens();
        if (amountOut == 0) revert ZeroFillAmount();
        if (approvalSpender != address(0) && !approvedSettlers[approvalSpender]) {
            revert UnauthorizedSettler();
        }
        for (uint256 i = 0; i < len; ) {
            if (!approvedSettlers[steps[i].target]) revert UnauthorizedSettler();
            unchecked {
                ++i;
            }
        }

        _requireEnabledToken(takerAsset);
        uint256 minFloorOut = _requireEnabledToken(makerAsset).minFloor;
        _checkSequencer();

        (uint256 safeTakerBefore, uint256 grossTakerReceived, uint256 makerSpent) = _runAtomicBatchLegs(
            takerAsset,
            makerAsset,
            amountOut,
            minFloorOut,
            approvalSpender,
            steps
        );

        uint256 feePaid;
        (netTakerReceived, feePaid) = _enforceOracleAndSettleFee(
            takerAsset,
            makerAsset,
            safeTakerBefore,
            grossTakerReceived,
            makerSpent
        );

        emit AtomicBatchRfqFilled(approvalSpender, len, takerAsset, makerAsset, netTakerReceived, makerSpent, feePaid);
    }

    function _runAtomicBatchLegs(
        address takerAsset,
        address makerAsset,
        uint256 amountOut,
        uint256 minFloorOut,
        address approvalSpender,
        BatchStep[] calldata steps
    ) internal returns (uint256 safeTakerBefore, uint256 grossTakerReceived, uint256 makerSpent) {
        uint256 safeMakerBefore = IERC20(makerAsset).balanceOf(safe);
        if (safeMakerBefore < amountOut || safeMakerBefore - amountOut < minFloorOut) {
            revert FloorBreached();
        }
        safeTakerBefore = IERC20(takerAsset).balanceOf(safe);

        // 1 & 2. Pull scoped `amountOut`, approve decoupled spender, execute batch, zero allowance
        uint256 pulled = _pullMakerFromSafe(makerAsset, amountOut);
        _executeApprovedBatch(makerAsset, pulled, approvalSpender, steps);

        // 3 & 4. Sweep proceeds back to Safe & measure exact net Safe deltas
        (grossTakerReceived, makerSpent) =
            _sweepAndMeasureSafeDeltas(takerAsset, makerAsset, safeTakerBefore, safeMakerBefore, minFloorOut);
    }

    function _pullMakerFromSafe(address makerAsset, uint256 amountOut) internal returns (uint256 pulled) {
        uint256 adapterOutBefore = IERC20(makerAsset).balanceOf(address(this));
        _safeTransferOut(makerAsset, address(this), amountOut);
        pulled = IERC20(makerAsset).balanceOf(address(this)) - adapterOutBefore;
        if (pulled < amountOut) revert SafeTransferShortfall();
    }

    function _sweepAndMeasureSafeDeltas(
        address takerAsset,
        address makerAsset,
        uint256 safeTakerBefore,
        uint256 safeMakerBefore,
        uint256 minFloorOut
    ) internal returns (uint256 grossTakerReceived, uint256 makerSpent) {
        uint256 leftoverOut = IERC20(makerAsset).balanceOf(address(this));
        if (leftoverOut > 0) IERC20(makerAsset).safeTransfer(safe, leftoverOut);
        uint256 adapterIn = IERC20(takerAsset).balanceOf(address(this));
        if (adapterIn > 0) IERC20(takerAsset).safeTransfer(safe, adapterIn);

        uint256 safeMakerAfter = IERC20(makerAsset).balanceOf(safe);
        if (safeMakerAfter < minFloorOut) revert FloorBreached();
        if (safeMakerBefore <= safeMakerAfter) revert ZeroFillAmount();
        makerSpent = safeMakerBefore - safeMakerAfter;

        uint256 safeTakerAfter = IERC20(takerAsset).balanceOf(safe);
        if (safeTakerAfter <= safeTakerBefore) revert ZeroFillAmount();
        grossTakerReceived = safeTakerAfter - safeTakerBefore;
    }

    function _executeApprovedBatch(
        address makerAsset,
        uint256 pulled,
        address approvalSpender,
        BatchStep[] calldata steps
    ) internal {
        if (approvalSpender != address(0)) {
            IERC20(makerAsset).forceApprove(approvalSpender, pulled);
        }
        uint256 len = steps.length;
        for (uint256 i = 0; i < len; ) {
            (bool ok, ) = steps[i].target.call(steps[i].callData);
            if (!ok) revert SettlerCallFailed();
            unchecked {
                ++i;
            }
        }
        if (approvalSpender != address(0)) {
            IERC20(makerAsset).forceApprove(approvalSpender, 0);
        }
    }

    function _runAtomicSettlerLegs(
        address takerAsset,
        address makerAsset,
        uint256 amountOut,
        uint256 minFloorOut,
        address settler,
        bytes calldata settlerCallData
    ) internal returns (uint256 safeTakerBefore, uint256 grossTakerReceived, uint256 makerSpent) {
        uint256 safeMakerBefore = IERC20(makerAsset).balanceOf(safe);
        if (safeMakerBefore < amountOut || safeMakerBefore - amountOut < minFloorOut) {
            revert FloorBreached();
        }
        safeTakerBefore = IERC20(takerAsset).balanceOf(safe);

        // 1. Pull scoped `amountOut` from client Safe to adapter strictly for this atomic tx
        {
            uint256 adapterOutBefore = IERC20(makerAsset).balanceOf(address(this));
            _safeTransferOut(makerAsset, address(this), amountOut);
            uint256 pulled = IERC20(makerAsset).balanceOf(address(this)) - adapterOutBefore;
            if (pulled < amountOut) revert SafeTransferShortfall();

            // 2. Approve exact amount -> execute whitelisted settler -> immediately zero allowance
            IERC20(makerAsset).forceApprove(settler, pulled);
            (bool ok, ) = settler.call(settlerCallData);
            IERC20(makerAsset).forceApprove(settler, 0);
            if (!ok) revert SettlerCallFailed();
        }

        // 3. Sweep 100% of takerAsset proceeds and any leftover makerAsset back into client Safe
        {
            uint256 leftoverOut = IERC20(makerAsset).balanceOf(address(this));
            if (leftoverOut > 0) IERC20(makerAsset).safeTransfer(safe, leftoverOut);
            uint256 adapterIn = IERC20(takerAsset).balanceOf(address(this));
            if (adapterIn > 0) IERC20(takerAsset).safeTransfer(safe, adapterIn);
        }

        // 4. Measure exact net deltas directly on client Safe
        uint256 safeMakerAfter = IERC20(makerAsset).balanceOf(safe);
        if (safeMakerAfter < minFloorOut) revert FloorBreached();
        if (safeMakerBefore <= safeMakerAfter) revert ZeroFillAmount();
        makerSpent = safeMakerBefore - safeMakerAfter;

        uint256 safeTakerAfter = IERC20(takerAsset).balanceOf(safe);
        if (safeTakerAfter <= safeTakerBefore) revert ZeroFillAmount();
        grossTakerReceived = safeTakerAfter - safeTakerBefore;
    }

    // -------------------------------------------------------------------------
    // Safe-Only Governance Functions (Client Retains 100% Control)
    // -------------------------------------------------------------------------

    function setOperator(address newOperator) external onlySafe {
        emit OperatorUpdated(operator, newOperator);
        operator = newOperator;
    }

    function setPaused(bool _paused) external onlySafe {
        paused = _paused;
        emit PausedUpdated(_paused);
    }

    function setRfqSender(address sender, bool allowed) external onlySafe {
        if (sender == address(0)) revert ZeroAddress();
        approvedRfqSenders[sender] = allowed;
        emit RfqSenderUpdated(sender, allowed);
    }

    function setSettler(address settler, bool allowed) external onlySafe {
        if (settler == address(0) || settler == safe || settler == address(this)) revert InvalidConfig();
        if (tokenConfigs[settler].enabled) revert InvalidConfig();
        approvedSettlers[settler] = allowed;
        emit SettlerUpdated(settler, allowed);
    }

    function setTokenConfig(
        address token,
        address priceFeed,
        uint8 tokenDecimals,
        uint32 maxStaleSecs,
        uint256 minFloor,
        bool enabled
    ) external onlySafe {
        if (token == address(0) || token == safe || token == address(this)) revert InvalidConfig();
        if (approvedSettlers[token]) revert InvalidConfig();

        uint8 feedDecimals = 0;
        if (enabled) {
            if (priceFeed == address(0) || tokenDecimals > 18 || maxStaleSecs == 0) revert InvalidConfig();
            feedDecimals = AggregatorV3Interface(priceFeed).decimals();
            if (feedDecimals > 18) revert InvalidConfig();
        }

        tokenConfigs[token] = TokenConfig({
            priceFeed: priceFeed,
            tokenDecimals: tokenDecimals,
            feedDecimals: feedDecimals,
            maxStaleSecs: maxStaleSecs,
            enabled: enabled,
            minFloor: minFloor
        });

        emit TokenConfigured(token, priceFeed, maxStaleSecs, minFloor, enabled);
    }

    function setRiskAndFeeParams(
        uint16 _maxDeviationBps,
        uint16 _flatFeeBps,
        uint16 _surplusShareBps,
        address _feeRecipient,
        address _sequencerUptimeFeed,
        uint32 _sequencerGracePeriod
    ) external onlySafe {
        if (_maxDeviationBps > MAX_DEVIATION_BPS) revert InvalidConfig();
        if (_flatFeeBps > MAX_FLAT_FEE_BPS) revert InvalidConfig();
        if (_surplusShareBps > MAX_SURPLUS_SHARE_BPS) revert InvalidConfig();
        if ((_flatFeeBps > 0 || _surplusShareBps > 0) && _feeRecipient == address(0)) revert ZeroAddress();
        if (_feeRecipient == safe || _feeRecipient == address(this)) revert InvalidConfig();

        maxDeviationBps = _maxDeviationBps;
        flatFeeBps = _flatFeeBps;
        surplusShareBps = _surplusShareBps;
        feeRecipient = _feeRecipient;
        sequencerUptimeFeed = _sequencerUptimeFeed;
        sequencerGracePeriod = _sequencerGracePeriod;

        emit RiskAndFeeUpdated(
            _maxDeviationBps,
            _flatFeeBps,
            _surplusShareBps,
            _feeRecipient,
            _sequencerUptimeFeed,
            _sequencerGracePeriod
        );
    }

    function setAlphaFeeRecipient(address newRecipient) external onlySafe {
        if (newRecipient == safe || newRecipient == address(this)) revert InvalidConfig();
        emit AlphaFeeRecipientUpdated(alphaFeeRecipient, newRecipient);
        alphaFeeRecipient = newRecipient;
    }

    /// @notice Sweeps any accidental dust sent directly to this adapter back to the client Safe.
    function rescueToken(address token) external onlySafe {
        uint256 bal = IERC20(token).balanceOf(address(this));
        if (bal > 0) {
            IERC20(token).safeTransfer(safe, bal);
            emit DustRescuedToSafe(token, bal);
        }
    }

    // -------------------------------------------------------------------------
    // Public Views & EIP-712 Digest
    // -------------------------------------------------------------------------

    function hashKyberOrder(KyberRfqOrder calldata order) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    KYBER_ORDER_TYPEHASH,
                    order.takerAsset,
                    order.makerAsset,
                    order.signedTakerAmount,
                    order.signedMakerAmount,
                    order.signedAlphaFeeMaker,
                    order.recipient,
                    order.deadline,
                    order.nonce
                )
            )
        );
    }

    // -------------------------------------------------------------------------
    // Internal Oracle, Sequencer & Safe Module Helpers
    // -------------------------------------------------------------------------

    function _requireEnabledToken(address token) internal view returns (TokenConfig memory cfg) {
        cfg = tokenConfigs[token];
        if (!cfg.enabled) revert TokenNotEnabled(token);
    }

    function _checkSequencer() internal view {
        address seq = sequencerUptimeFeed;
        if (seq == address(0)) return;

        (, int256 answer, uint256 startedAt, , ) = AggregatorV3Interface(seq).latestRoundData();
        if (answer != 0 || startedAt == 0) revert SequencerDown();
        if (block.timestamp < startedAt || block.timestamp - startedAt <= sequencerGracePeriod) {
            revert GracePeriodNotOver();
        }
    }

    function _readOraclePrice(TokenConfig memory cfg) internal view returns (uint256) {
        (uint80 roundId, int256 answer, , uint256 updatedAt, uint80 answeredInRound) =
            AggregatorV3Interface(cfg.priceFeed).latestRoundData();

        if (answer <= 0 || updatedAt == 0 || answeredInRound < roundId) revert InvalidOraclePrice();
        if (block.timestamp < updatedAt || block.timestamp - updatedAt > cfg.maxStaleSecs) {
            revert StaleOraclePrice();
        }
        return uint256(answer);
    }

    /// @dev Enforces Chainlink USD value parity (net of fee, verified on actual post-fee Safe balance)
    ///      and transfers optional fee from Safe.
    function _enforceOracleAndSettleFee(
        address takerAsset,
        address makerAsset,
        uint256 safeTakerBefore,
        uint256 grossTakerReceived,
        uint256 makerSpent
    ) internal returns (uint256 netTakerReceived, uint256 feePaid) {
        TokenConfig memory cfgIn = tokenConfigs[takerAsset];
        TokenConfig memory cfgOut = tokenConfigs[makerAsset];

        uint256 priceIn = _readOraclePrice(cfgIn);
        uint256 priceOut = _readOraclePrice(cfgOut);

        uint256 usdIn18 = _toUsd18(grossTakerReceived, cfgIn.tokenDecimals, priceIn, cfgIn.feedDecimals, Math.Rounding.Floor);
        uint256 usdOut18 = _toUsd18(makerSpent, cfgOut.tokenDecimals, priceOut, cfgOut.feedDecimals, Math.Rounding.Ceil);

        feePaid = _computeFee(grossTakerReceived, usdIn18, usdOut18, cfgIn.tokenDecimals, priceIn, cfgIn.feedDecimals);
        if (feePaid > 0) {
            _safeTransferOut(takerAsset, feeRecipient, feePaid);
        }

        // Measure actual net gain inside client Safe AFTER optional fee transfer
        uint256 safeTakerFinal = IERC20(takerAsset).balanceOf(safe);
        if (safeTakerFinal <= safeTakerBefore) revert OraclePriceGuardBreached();
        netTakerReceived = safeTakerFinal - safeTakerBefore;

        uint256 netUsdIn18 = feePaid == 0
            ? usdIn18
            : _toUsd18(netTakerReceived, cfgIn.tokenDecimals, priceIn, cfgIn.feedDecimals, Math.Rounding.Floor);

        // 512-bit overflow-proof oracle parity check (rounded UP against operator)
        uint256 minAllowedUsdIn18 = Math.mulDiv(usdOut18, BPS_DENOM - maxDeviationBps, BPS_DENOM, Math.Rounding.Ceil);
        if (netUsdIn18 < minAllowedUsdIn18) {
            revert OraclePriceGuardBreached();
        }
    }

    function _computeFee(
        uint256 grossTakerReceived,
        uint256 usdIn18,
        uint256 usdOut18,
        uint8 takerDecimals,
        uint256 priceIn,
        uint8 feedDecimalsIn
    ) internal view returns (uint256 feePaid) {
        if (feeRecipient == address(0) || (flatFeeBps == 0 && surplusShareBps == 0)) return 0;

        uint256 flatFee = flatFeeBps > 0 ? Math.mulDiv(grossTakerReceived, flatFeeBps, BPS_DENOM) : 0;
        uint256 surplusFee = 0;

        if (surplusShareBps > 0 && usdIn18 > usdOut18) {
            uint256 surplusTakerWei = _fromUsd18(usdIn18 - usdOut18, takerDecimals, priceIn, feedDecimalsIn);
            surplusFee = Math.mulDiv(surplusTakerWei, surplusShareBps, BPS_DENOM);
        }

        feePaid = flatFee + surplusFee;
        if (feePaid >= grossTakerReceived) return 0;
    }

    function _toUsd18(
        uint256 amount,
        uint8 tokenDecimals,
        uint256 price,
        uint8 feedDecimals,
        Math.Rounding rounding
    ) internal pure returns (uint256) {
        uint256 combined = uint256(tokenDecimals) + uint256(feedDecimals);
        if (combined > 18) {
            return Math.mulDiv(amount, price, 10 ** (combined - 18), rounding);
        }
        return Math.mulDiv(amount, price * (10 ** (18 - combined)), 1, rounding);
    }

    function _fromUsd18(
        uint256 usd18,
        uint8 tokenDecimals,
        uint256 price,
        uint8 feedDecimals
    ) internal pure returns (uint256) {
        uint256 combined = uint256(tokenDecimals) + uint256(feedDecimals);
        if (combined > 18) {
            return Math.mulDiv(usd18, 10 ** (combined - 18), price, Math.Rounding.Floor);
        }
        return Math.mulDiv(usd18, 1, price * (10 ** (18 - combined)), Math.Rounding.Floor);
    }

    /// @dev Executes an ERC-20 transfer directly from the client Safe using Operation.Call (0) ONLY.
    function _safeTransferOut(address token, address to, uint256 amount) internal {
        bytes memory data = abi.encodeCall(IERC20.transfer, (to, amount));
        bool ok = ISafe(safe).execTransactionFromModule(token, 0, data, ISafe.Operation.Call);
        if (!ok) revert SafeModuleCallFailed();
    }
}
