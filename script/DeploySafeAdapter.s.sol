// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {NOC_SafeAdapter} from "../src/NOC_SafeAdapter.sol";

/// @notice Deploys an isolated Zero-Deposit, Non-Custodial NOC_SafeAdapter (V1.2) for a client Safe.
///         Auto-configures official Chainlink L2 Sequencer Uptime Feeds where applicable:
///           - Base Mainnet (8453):      0xBCF85224fc0756B9Fa45aA7892530B47e10b6433 (grace 3600s)
///           - Arbitrum One (42161):     0xFdB631F5EE196F0ed6FAa767959853A9F217697D (grace 3600s)
///           - Monad Mainnet (143):      address(0) (L1, no L2 sequencer feed)
///           - Arc Mainnet (5042):       address(0) (L1, no L2 sequencer feed)
///           - Arc Testnet (5042002):    address(0) (L1 testnet, no L2 sequencer feed)
///           - BNB Smart Chain (56):     address(0) (L1, no L2 sequencer feed)
///           - Ink (57073) / 4663:       override via SEQUENCER_FEED when Chainlink sequencer feed is live
///
/// Required env vars:
///   CLIENT_SAFE          Client-owned Gnosis Safe address (immutable policy owner)
///   OPERATOR             Quoting signer / atomic execution caller
///   FEE_RECIPIENT        Profit-share receiver (configurable only by CLIENT_SAFE)
///   ALPHA_FEE_RECIPIENT  Dedicated venue alpha-fee escrow wallet (configurable only by CLIENT_SAFE)
///
/// Optional env vars:
///   MAX_DEVIATION_BPS    Max allowed discount below Chainlink USD oracle in bps (default: 50 = 0.50%)
///   SEQUENCER_FEED       Manual override for Chainlink L2 sequencer uptime feed
///   SEQUENCER_GRACE      Manual override for L2 sequencer grace period in seconds
///
/// Example:
///   forge script script/DeploySafeAdapter.s.sol --rpc-url $RPC_URL --account deployer --broadcast --verify
contract DeploySafeAdapter is Script {
    address internal constant BASE_SEQUENCER_FEED = 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433;
    address internal constant ARB_SEQUENCER_FEED = 0xFdB631F5EE196F0ed6FAa767959853A9F217697D;

    function run() external returns (NOC_SafeAdapter adapter) {
        address clientSafe = vm.envAddress("CLIENT_SAFE");
        address operator = vm.envAddress("OPERATOR");
        address feeRecipient = vm.envAddress("FEE_RECIPIENT");
        address alphaFeeRecipient = vm.envAddress("ALPHA_FEE_RECIPIENT");
        uint16 maxDeviationBps = uint16(vm.envOr("MAX_DEVIATION_BPS", uint256(50)));

        (address defaultSeq, uint32 defaultGrace) = _defaultSequencerForChain(block.chainid);
        address seqFeed = vm.envOr("SEQUENCER_FEED", defaultSeq);
        uint32 seqGrace = uint32(vm.envOr("SEQUENCER_GRACE", uint256(defaultGrace)));

        vm.startBroadcast();
        adapter = new NOC_SafeAdapter(
            clientSafe,
            operator,
            feeRecipient,
            alphaFeeRecipient,
            maxDeviationBps,
            seqFeed,
            seqGrace
        );
        vm.stopBroadcast();

        console2.log("NOC_SafeAdapter V1.2 deployed:", address(adapter));
        console2.log("ChainId:", block.chainid);
        console2.log("Client Safe (immutable):", clientSafe);
        console2.log("Operator:", operator);
        console2.log("Fee Recipient:", feeRecipient);
        console2.log("AlphaFee Escrow Recipient:", alphaFeeRecipient);
        console2.log("Sequencer Uptime Feed:", seqFeed);
    }

    function _defaultSequencerForChain(uint256 chainId) internal pure returns (address feed, uint32 grace) {
        if (chainId == 8453) return (BASE_SEQUENCER_FEED, 3600);
        if (chainId == 42161) return (ARB_SEQUENCER_FEED, 3600);
        return (address(0), 0);
    }
}
