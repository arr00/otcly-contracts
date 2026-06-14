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
    address public feeRecipient;

    function setUp() public override {
        super.setUp();

        feeRecipient = makeAddr("Fee Recipient");
        otcSettlement = new OTCSettlementMock(feeRecipient, address(permit2));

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

    function test_fillOrder_vanilla(uint256 amountIn, uint256 amountOut) public {
        vm.assume(amountIn <= 1000 ether);
        vm.assume(amountOut <= 1000 ether);

        OTCSettlement.Order memory order = OTCSettlement.Order({
            maker: maker.addr,
            taker: taker.addr,
            tokenIn: address(tokenIn),
            tokenOut: address(tokenOut),
            amountIn: amountIn,
            amountOut: amountOut,
            nonce: 0,
            deadline: block.timestamp + 1 hours
        });

        bytes32 orderHash = hashOrder(order);

        bytes32 makerPermit2TypedDataHash = otcSettlement.hashPermitWitnessTransferFrom(
            orderToMakerPermitTransferFrom(order), orderHash, otcSettlement.WITNESS_TYPE_STRING()
        );

        bytes32 takerPermit2TypedDataHash =
            otcSettlement.hashPermitTransferFrom(orderToTakerPermitTransferFrom(order, 0, block.timestamp + 1 hours));

        bytes memory makerSignature;
        {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(maker.privateKey, makerPermit2TypedDataHash);
            makerSignature = abi.encodePacked(r, s, v);
        }

        bytes memory takerSignature;
        {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(taker.privateKey, takerPermit2TypedDataHash);
            takerSignature = abi.encodePacked(r, s, v);
        }

        vm.prank(taker.addr);
        otcSettlement.fillOrder(order, makerSignature, 0, block.timestamp + 1 hours, takerSignature);

        assertEq(tokenIn.balanceOf(maker.addr), 1000 ether - amountIn);
        assertEq(tokenOut.balanceOf(maker.addr), amountOut);

        assertEq(tokenIn.balanceOf(taker.addr), amountIn);
        assertEq(tokenOut.balanceOf(taker.addr), 1000 ether - amountOut);
    }

    function test_fillOrder_withInvalidTaker() public {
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

        address invalidTaker = makeAddr("Invalid Taker");
        vm.prank(invalidTaker);
        vm.expectRevert(OTCSettlement.InvalidTaker.selector);
        otcSettlement.fillOrder(order, bytes(""), 0, block.timestamp + 1 hours, bytes(""));
    }

    function test_fillOrder_feeTransferFailed() public {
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

        bytes32 makerPermit2TypedDataHash = otcSettlement.hashPermitWitnessTransferFrom(
            orderToMakerPermitTransferFrom(order), orderHash, otcSettlement.WITNESS_TYPE_STRING()
        );

        bytes32 takerPermit2TypedDataHash =
            otcSettlement.hashPermitTransferFrom(orderToTakerPermitTransferFrom(order, 0, block.timestamp + 1 hours));

        bytes memory makerSignature;
        {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(maker.privateKey, makerPermit2TypedDataHash);
            makerSignature = abi.encodePacked(r, s, v);
        }

        bytes memory takerSignature;
        {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(taker.privateKey, takerPermit2TypedDataHash);
            takerSignature = abi.encodePacked(r, s, v);
        }

        vm.prank(feeRecipient);
        otcSettlement.transferOwnership(address(this));

        deal(taker.addr, 1 ether);
        vm.prank(taker.addr);
        vm.expectRevert(OTCSettlement.FeeTransferFailed.selector);
        otcSettlement.fillOrder{value: 1 ether}(order, makerSignature, 0, block.timestamp + 1 hours, takerSignature);
    }

    function test_fillOrder_withSufficientFee(uint256 minFee, uint256 feeSent) public {
        vm.assume(feeSent >= minFee);

        fillOrderWithFee(minFee, feeSent);
    }

    function test_fillOrder_withInsufficientFee(uint256 minFee, uint256 feeSent) public {
        vm.assume(feeSent < minFee);

        fillOrderWithFee(minFee, feeSent);
    }

    function fillOrderWithFee(uint256 minFee, uint256 feeSent) private {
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

        bytes32 makerPermit2TypedDataHash = otcSettlement.hashPermitWitnessTransferFrom(
            orderToMakerPermitTransferFrom(order), orderHash, otcSettlement.WITNESS_TYPE_STRING()
        );

        bytes32 takerPermit2TypedDataHash =
            otcSettlement.hashPermitTransferFrom(orderToTakerPermitTransferFrom(order, 0, block.timestamp + 1 hours));

        bytes memory makerSignature;
        {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(maker.privateKey, makerPermit2TypedDataHash);
            makerSignature = abi.encodePacked(r, s, v);
        }

        bytes memory takerSignature;
        {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(taker.privateKey, takerPermit2TypedDataHash);
            takerSignature = abi.encodePacked(r, s, v);
        }

        vm.prank(feeRecipient);
        otcSettlement.setMinFee(minFee);

        deal(taker.addr, feeSent);
        vm.prank(taker.addr);

        if (msg.sig == this.test_fillOrder_withInsufficientFee.selector) {
            vm.expectRevert(OTCSettlement.InsufficientFee.selector);
        }

        otcSettlement.fillOrder{value: feeSent}(order, makerSignature, 0, block.timestamp + 1 hours, takerSignature);

        if (msg.sig == this.test_fillOrder_withSufficientFee.selector) {
            assertEq(feeRecipient.balance, feeSent);
        }
    }

    function orderToMakerPermitTransferFrom(OTCSettlement.Order memory order)
        private
        view
        returns (ISignatureTransfer.PermitTransferFrom memory)
    {
        ISignatureTransfer.TokenPermissions memory tokenPermission =
            ISignatureTransfer.TokenPermissions({token: order.tokenIn, amount: order.amountIn});
        return ISignatureTransfer.PermitTransferFrom({
            permitted: tokenPermission, nonce: order.nonce, deadline: order.deadline
        });
    }

    function orderToTakerPermitTransferFrom(
        OTCSettlement.Order memory order,
        uint256 takerPermit2Nonce,
        uint256 takerPermit2Deadline
    ) private pure returns (ISignatureTransfer.PermitTransferFrom memory) {
        ISignatureTransfer.TokenPermissions memory tokenPermission =
            ISignatureTransfer.TokenPermissions({token: order.tokenOut, amount: order.amountOut});
        return ISignatureTransfer.PermitTransferFrom({
            permitted: tokenPermission, nonce: takerPermit2Nonce, deadline: takerPermit2Deadline
        });
    }

    function hashOrder(OTCSettlement.Order memory order) private view returns (bytes32) {
        return keccak256(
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
