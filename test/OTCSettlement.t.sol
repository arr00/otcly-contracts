// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import {Permit2Test} from "./helpers/Permit2Test.sol";
import {OTCSettlementMock, OTCSettlement} from "../src/mocks/OTCSettlementMock.sol";
import {ISignatureTransfer} from "permit2/src/interfaces/ISignatureTransfer.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC1271WalletMock} from "@openzeppelin/contracts/mocks/ERC1271WalletMock.sol";
import {SignatureVerification} from "permit2/src/libraries/SignatureVerification.sol";
import {SignatureExpired, InvalidNonce} from "permit2/src/PermitErrors.sol";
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
        amountIn = bound(amountIn, 0, 1000 ether);
        amountOut = bound(amountOut, 0, 1000 ether);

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

        (bytes memory makerSignature, bytes memory takerSignature) =
            signOrder(order, maker.privateKey, taker.privateKey, 0, block.timestamp + 1 hours);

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

        (bytes memory makerSignature, bytes memory takerSignature) =
            signOrder(order, maker.privateKey, taker.privateKey, 0, block.timestamp + 1 hours);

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

    /// @notice Open orders (taker == address(0)) may be filled by any caller, who receives `tokenIn`.
    function test_fillOrder_openOrderFilledByAnyone(uint256 amountIn, uint256 amountOut) public {
        amountIn = bound(amountIn, 0, 1000 ether);
        amountOut = bound(amountOut, 0, 1000 ether);

        // An arbitrary filler, distinct from any designated taker, with its own `tokenOut`.
        VmSafe.Wallet memory filler = vm.createWallet("Filler");
        deal(address(tokenOut), filler.addr, 1000 ether);
        vm.prank(filler.addr);
        tokenOut.approve(address(permit2), type(uint256).max);

        OTCSettlement.Order memory order = OTCSettlement.Order({
            maker: maker.addr,
            taker: address(0),
            tokenIn: address(tokenIn),
            tokenOut: address(tokenOut),
            amountIn: amountIn,
            amountOut: amountOut,
            nonce: 0,
            deadline: block.timestamp + 1 hours
        });

        (bytes memory makerSignature, bytes memory takerSignature) =
            signOrder(order, maker.privateKey, filler.privateKey, 0, block.timestamp + 1 hours);

        vm.prank(filler.addr);
        otcSettlement.fillOrder(order, makerSignature, 0, block.timestamp + 1 hours, takerSignature);

        assertEq(tokenIn.balanceOf(filler.addr), amountIn, "filler receives amountIn");
        assertEq(tokenIn.balanceOf(maker.addr), 1000 ether - amountIn);
        assertEq(tokenOut.balanceOf(maker.addr), amountOut, "maker receives amountOut");
        assertEq(tokenOut.balanceOf(filler.addr), 1000 ether - amountOut);
    }

    /// @notice An order whose deadline has passed is rejected by Permit2 on the maker leg.
    function test_fillOrder_revertsWhenExpired() public {
        vm.warp(1_000_000);

        OTCSettlement.Order memory order = OTCSettlement.Order({
            maker: maker.addr,
            taker: taker.addr,
            tokenIn: address(tokenIn),
            tokenOut: address(tokenOut),
            amountIn: 100 ether,
            amountOut: 100 ether,
            nonce: 0,
            deadline: block.timestamp - 1
        });

        (bytes memory makerSignature, bytes memory takerSignature) =
            signOrder(order, maker.privateKey, taker.privateKey, 0, block.timestamp + 1 hours);

        vm.prank(taker.addr);
        vm.expectRevert(abi.encodeWithSelector(SignatureExpired.selector, order.deadline));
        otcSettlement.fillOrder(order, makerSignature, 0, block.timestamp + 1 hours, takerSignature);
    }

    /// @notice A maker order can be filled at most once: its Permit2 nonce is single-use.
    function test_fillOrder_revertsOnReplay() public {
        OTCSettlement.Order memory order = OTCSettlement.Order({
            maker: maker.addr,
            taker: taker.addr,
            tokenIn: address(tokenIn),
            tokenOut: address(tokenOut),
            amountIn: 10 ether,
            amountOut: 5 ether,
            nonce: 7,
            deadline: block.timestamp + 1 hours
        });

        (bytes memory makerSignature, bytes memory takerSignature) =
            signOrder(order, maker.privateKey, taker.privateKey, 0, block.timestamp + 1 hours);

        vm.prank(taker.addr);
        otcSettlement.fillOrder(order, makerSignature, 0, block.timestamp + 1 hours, takerSignature);

        // The maker leg runs first; nonce 7 is already spent, so the second fill reverts there.
        (, bytes memory takerSignature2) =
            signOrder(order, maker.privateKey, taker.privateKey, 1, block.timestamp + 1 hours);
        vm.prank(taker.addr);
        vm.expectRevert(InvalidNonce.selector);
        otcSettlement.fillOrder(order, makerSignature, 1, block.timestamp + 1 hours, takerSignature2);
    }

    /// @notice The maker's witness binds every order field: a taker cannot settle the maker's
    /// signature against a cheaper order (here, a reduced amountOut).
    function test_fillOrder_witnessBindingPreventsTampering() public {
        OTCSettlement.Order memory signed = OTCSettlement.Order({
            maker: maker.addr,
            taker: taker.addr,
            tokenIn: address(tokenIn),
            tokenOut: address(tokenOut),
            amountIn: 100 ether,
            amountOut: 50 ether,
            nonce: 0,
            deadline: block.timestamp + 1 hours
        });
        (bytes memory makerSignature,) =
            signOrder(signed, maker.privateKey, taker.privateKey, 0, block.timestamp + 1 hours);

        // Taker tampers amountOut down to 1 and signs a matching (cheaper) taker permit.
        OTCSettlement.Order memory tampered = signed;
        tampered.amountOut = 1 ether;
        (, bytes memory takerSignature) =
            signOrder(tampered, maker.privateKey, taker.privateKey, 0, block.timestamp + 1 hours);

        // The maker leg recomputes the witness from `tampered`, so the maker's signature no longer recovers.
        vm.prank(taker.addr);
        vm.expectRevert(SignatureVerification.InvalidSigner.selector);
        otcSettlement.fillOrder(tampered, makerSignature, 0, block.timestamp + 1 hours, takerSignature);
    }

    /// @notice A maker that is an ERC-1271 smart-contract wallet can sign orders (verified via Permit2).
    function test_fillOrder_erc1271Maker() public {
        ERC1271WalletMock makerWallet = new ERC1271WalletMock(maker.addr);
        deal(address(tokenIn), address(makerWallet), 1000 ether);
        vm.prank(address(makerWallet));
        tokenIn.approve(address(permit2), type(uint256).max);

        OTCSettlement.Order memory order = OTCSettlement.Order({
            maker: address(makerWallet),
            taker: taker.addr,
            tokenIn: address(tokenIn),
            tokenOut: address(tokenOut),
            amountIn: 100 ether,
            amountOut: 50 ether,
            nonce: 0,
            deadline: block.timestamp + 1 hours
        });

        // The wallet validates signatures produced by its owner (maker.addr).
        (bytes memory makerSignature, bytes memory takerSignature) =
            signOrder(order, maker.privateKey, taker.privateKey, 0, block.timestamp + 1 hours);

        vm.prank(taker.addr);
        otcSettlement.fillOrder(order, makerSignature, 0, block.timestamp + 1 hours, takerSignature);

        assertEq(tokenIn.balanceOf(taker.addr), 100 ether, "taker receives amountIn");
        assertEq(tokenOut.balanceOf(address(makerWallet)), 50 ether, "wallet maker receives amountOut");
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

        (bytes memory makerSignature, bytes memory takerSignature) =
            signOrder(order, maker.privateKey, taker.privateKey, 0, block.timestamp + 1 hours);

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

    /// @dev Produces the maker (witness) and taker (plain) Permit2 signatures for an order,
    /// signed by the given private keys.
    function signOrder(
        OTCSettlement.Order memory order,
        uint256 makerPrivateKey,
        uint256 takerPrivateKey,
        uint256 takerPermit2Nonce,
        uint256 takerPermit2Deadline
    ) private view returns (bytes memory makerSignature, bytes memory takerSignature) {
        bytes32 makerDigest = otcSettlement.hashPermitWitnessTransferFrom(
                orderToMakerPermitTransferFrom(order), hashOrder(order), otcSettlement.WITNESS_TYPE_STRING()
            );
        {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(makerPrivateKey, makerDigest);
            makerSignature = abi.encodePacked(r, s, v);
        }

        bytes32 takerDigest = otcSettlement.hashPermitTransferFrom(
            orderToTakerPermitTransferFrom(order, takerPermit2Nonce, takerPermit2Deadline)
        );
        {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(takerPrivateKey, takerDigest);
            takerSignature = abi.encodePacked(r, s, v);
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
