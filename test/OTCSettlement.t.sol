// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import {Permit2Test} from "./helpers/Permit2Test.sol";
import {OTCSettlementMock, OTCSettlement} from "../src/mocks/OTCSettlementMock.sol";
import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {VmSafe} from "forge-std/Vm.sol";

contract OTCSettlementTest is Permit2Test {
    OTCSettlementMock public otcSettlement;
    ERC20 public tokenIn;
    ERC20 public tokenOut;

    VmSafe.Wallet public maker;
    VmSafe.Wallet public taker;

    function setUp() public override {
        super.setUp();
        otcSettlement = new OTCSettlementMock(address(this), address(permit2));

        tokenIn = new ERC20("Token In", "TIN");
        tokenOut = new ERC20("Token Out", "TOUT");

        maker = vm.createWallet("Maker");
        taker = vm.createWallet("Taker");

        deal(address(tokenIn), maker.addr, 1000 ether);
        deal(address(tokenOut), taker.addr, 1000 ether);

        vm.prank(maker.addr);
        tokenIn.approve(address(permit2), type(uint256).max);

        vm.prank(taker.addr);
        tokenOut.approve(address(permit2), type(uint256).max);
    }

    function testFillOrder() public {
        OTCSettlement.Order memory order = OTCSettlement.Order({
            maker: maker.addr,
            taker: taker.addr,
            tokenIn: address(tokenIn),
            tokenOut: address(tokenOut),
            amountIn: 100 ether,
            amountOut: 100 ether,
            nonce: 0,
            deadline: block.timestamp + 1 hours
        });

        bytes32 orderHash = hashOrder(order);

        bytes32 makerPermit2TypedDataHash = otcSettlement
            .hashPermitWitnessTransferFrom(
                orderToMakerPermitTransferFrom(order),
                orderHash,
                otcSettlement.WITNESS_TYPE_STRING()
            );

        bytes32 takerPermit2TypedDataHash = otcSettlement
            .hashPermitTransferFrom(
                orderToTakerPermitTransferFrom(
                    order,
                    0,
                    block.timestamp + 1 hours
                )
            );

        bytes memory makerSignature;
        {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(
                maker.privateKey,
                makerPermit2TypedDataHash
            );
            makerSignature = abi.encodePacked(r, s, v);
        }

        bytes memory takerSignature;
        {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(
                taker.privateKey,
                takerPermit2TypedDataHash
            );
            takerSignature = abi.encodePacked(r, s, v);
        }

        vm.prank(taker.addr);
        otcSettlement.fillOrder(
            order,
            makerSignature,
            0,
            block.timestamp + 1 hours,
            takerSignature
        );

        assertEq(tokenIn.balanceOf(maker.addr), 900 ether);
        assertEq(tokenOut.balanceOf(maker.addr), 100 ether);

        assertEq(tokenIn.balanceOf(taker.addr), 100 ether);
        assertEq(tokenOut.balanceOf(taker.addr), 900 ether);
    }

    function orderToMakerPermitTransferFrom(
        OTCSettlement.Order memory order
    ) public view returns (ISignatureTransfer.PermitTransferFrom memory) {
        ISignatureTransfer.TokenPermissions
            memory tokenPermission = ISignatureTransfer.TokenPermissions({
                token: order.tokenIn,
                amount: order.amountIn
            });
        return
            ISignatureTransfer.PermitTransferFrom({
                permitted: tokenPermission,
                nonce: order.nonce,
                deadline: order.deadline
            });
    }

    function orderToTakerPermitTransferFrom(
        OTCSettlement.Order memory order,
        uint256 takerPermit2Nonce,
        uint256 takerPermit2Deadline
    ) public pure returns (ISignatureTransfer.PermitTransferFrom memory) {
        ISignatureTransfer.TokenPermissions
            memory tokenPermission = ISignatureTransfer.TokenPermissions({
                token: order.tokenOut,
                amount: order.amountOut
            });
        return
            ISignatureTransfer.PermitTransferFrom({
                permitted: tokenPermission,
                nonce: takerPermit2Nonce,
                deadline: takerPermit2Deadline
            });
    }

    function hashOrder(
        OTCSettlement.Order memory order
    ) public view returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    otcSettlement.ORDER_TYPEHASH(),
                    order.maker,
                    order.taker,
                    order.tokenIn,
                    order.tokenOut,
                    order.amountIn,
                    order.amountOut,
                    order.nonce,
                    order.deadline
                )
            );
    }
}
