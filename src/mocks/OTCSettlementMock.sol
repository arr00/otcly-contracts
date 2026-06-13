// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import {OTCSettlement} from "../OTCSettlement.sol";
import {PermitHash} from "permit2/src/libraries/PermitHash.sol";
import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";

contract OTCSettlementMock is OTCSettlement {
    bytes32 private immutable _PERMIT2_DOMAIN_SEPARATOR;

    constructor(address owner, address permit2) OTCSettlement(owner, permit2) {
        _PERMIT2_DOMAIN_SEPARATOR = IPermit2(permit2).DOMAIN_SEPARATOR();
    }

    function hashPermitWitnessTransferFrom(
        ISignatureTransfer.PermitTransferFrom memory permit,
        bytes32 witness,
        string calldata witnessTypeString
    ) public view returns (bytes32) {
        return
            _hashPermit2TypedData(
                this.hashWithWitness(permit, witness, witnessTypeString)
            );
    }

    function hashPermitTransferFrom(
        ISignatureTransfer.PermitTransferFrom calldata permit
    ) public view returns (bytes32) {
        return _hashPermit2TypedData(this.hash(permit));
    }

    function hashWithWitness(
        ISignatureTransfer.PermitTransferFrom calldata permit,
        bytes32 witness,
        string calldata witnessTypeString
    ) public view returns (bytes32) {
        return PermitHash.hashWithWitness(permit, witness, witnessTypeString);
    }

    function hash(
        ISignatureTransfer.PermitTransferFrom calldata permit
    ) public view returns (bytes32) {
        return PermitHash.hash(permit);
    }

    function _hashPermit2TypedData(
        bytes32 dataHash
    ) private view returns (bytes32) {
        return
            keccak256(
                abi.encodePacked(
                    "\x19\x01",
                    _PERMIT2_DOMAIN_SEPARATOR,
                    dataHash
                )
            );
    }
}
