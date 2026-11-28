// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {ConfidentialOTCSettlement} from "../../src/confidential/ConfidentialOTCSettlement.sol";

/**
 * Deploys ConfidentialOTCSettlement. The owner only controls the registration fee (zero by default).
 *
 *   forge script script/confidential/DeployConfidentialOTC.s.sol \
 *     --profile confidential --rpc-url $SEPOLIA_RPC_URL --broadcast
 *
 * Set OWNER to use an address other than the broadcaster.
 */
contract DeployConfidentialOTC is Script {
    function run() external returns (ConfidentialOTCSettlement settlement) {
        address owner = vm.envOr("OWNER", address(0));

        vm.startBroadcast();
        if (owner == address(0)) owner = msg.sender;
        settlement = new ConfidentialOTCSettlement(owner);
        vm.stopBroadcast();

        // Catches the classic mismatch: ZamaConfig has no coprocessor for this chain id, so the
        // contract would be inert. Reverts the script rather than leaving a dead deployment.
        require(settlement.confidentialProtocolId() != 0, "Zama protocol unsupported on this chain");

        console.log("settlement", address(settlement));
        console.log("owner     ", owner);
        console.log("protocolId", settlement.confidentialProtocolId());
        console.log("");
        console.log("Set NEXT_PUBLIC_CONFIDENTIAL_SETTLEMENT_SEPOLIA in otcly-fe to this address.");
    }
}
