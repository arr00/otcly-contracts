// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";
import {SignatureTransferHelper} from "./helpers/SignatureTransferHelper.sol";

contract OTCSettlement is EIP712 {
    using SignatureTransferHelper for IPermit2;

    struct Order {
        address maker;
        address taker;
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint256 amountOut;
        uint256 nonce;
        uint256 deadline;
    }

    event OrderFilled(
        address indexed maker,
        address indexed taker,
        Order order
    );

    error InvalidSignature();
    error InvalidTaker();

    bytes32 public immutable ORDER_TYPEHASH =
        keccak256(
            "Order(address maker,address taker,address tokenIn,address tokenOut,uint256 amountIn,uint256 amountOut,uint256 nonce,uint256 deadline)"
        );

    IPermit2 public immutable PERMIT2;

    constructor(address permit2) EIP712("OTCSettlement", "1.0.0") {
        PERMIT2 = IPermit2(permit2);
    }

    function fillOrder(
        Order calldata order,
        bytes calldata makerSignature,
        uint256 takerPermit2Nonce,
        uint256 takerPermit2Deadline,
        bytes calldata takerPermitSignature
    ) external {
        require(
            order.taker == address(0) || order.taker == msg.sender,
            InvalidTaker()
        );

        (
            bytes memory makerOrderSignature,
            bytes memory makerPermitSignature
        ) = abi.decode(makerSignature, (bytes, bytes));

        address cachedMaker = order.maker;

        {
            bytes32 digest = _hashTypedDataV4(
                keccak256(
                    abi.encode(
                        _ORDER_TYPEHASH,
                        cachedMaker,
                        order.taker,
                        order.tokenIn,
                        order.tokenOut,
                        order.amountIn,
                        order.amountOut,
                        order.nonce,
                        order.deadline
                    )
                )
            );
            require(
                SignatureChecker.isValidSignatureNow(
                    cachedMaker,
                    digest,
                    makerOrderSignature
                ),
                InvalidSignature()
            );
        }

        PERMIT2.permitTransferFromHelper(
            order.tokenIn,
            cachedMaker,
            msg.sender,
            order.amountIn,
            makerPermitSignature,
            order.nonce,
            order.deadline
        );
        PERMIT2.permitTransferFromHelper(
            order.tokenOut,
            msg.sender,
            cachedMaker,
            order.amountOut,
            takerPermitSignature,
            takerPermit2Nonce,
            takerPermit2Deadline
        );

        emit OrderFilled(cachedMaker, msg.sender, order);
    }
}
