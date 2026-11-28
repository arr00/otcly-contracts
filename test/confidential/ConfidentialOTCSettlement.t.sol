// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {euint64, externalEuint64} from "encrypted-types/EncryptedTypes.sol";
import {FheType} from "forge-fhevm/fhevm-host/contracts/shared/FheType.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ERC7984} from "@openzeppelin/confidential-contracts/token/ERC7984/ERC7984.sol";
import {ConfidentialOTCBase} from "./ConfidentialOTCBase.t.sol";
import {ConfidentialOTCSettlement} from "../../src/confidential/ConfidentialOTCSettlement.sol";
import {ERC7984Mock} from "../../src/confidential/mocks/ERC7984Mock.sol";

contract ConfidentialOTCSettlementTest is ConfidentialOTCBase {
    // -------------------------------------------------------------------------------------
    // settlement outcomes
    // -------------------------------------------------------------------------------------

    /// @dev Also the gate on registerAmounts' `FHE.allow(handleOut, tokenOut)` grant: without it the
    /// token cannot compute on the pushed handle and this fails with ACLNotAllowed.
    function test_movesBothLegsInFullWhenBothSidesAreFunded() public {
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) =
            _setupOrder(MAKER_BALANCE, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);

        _fill(taker, order, sig);

        bytes32 ok = _outcomeHandle();
        assertTrue(_outcomeAs(ok, TAKER_PK), "taker reads outcome");
        assertTrue(_outcomeAs(ok, MAKER_PK), "maker reads outcome");

        assertEq(_balanceOf(tokenIn, maker), MAKER_BALANCE - AMOUNT_IN);
        assertEq(_balanceOf(tokenIn, taker), AMOUNT_IN);
        assertEq(_balanceOf(tokenOut, taker), TAKER_BALANCE - AMOUNT_OUT);
        assertEq(_balanceOf(tokenOut, maker), AMOUNT_OUT);
        assertTrue(settlement.orderConsumed(maker, settlement.hashOrder(order)));
    }

    function test_movesNothingAndRefundsTakerWhenMakerUnderfunded() public {
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) =
            _setupOrder(AMOUNT_IN - 1, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);

        _fill(taker, order, sig);

        assertFalse(_outcomeAs(_outcomeHandle(), TAKER_PK));
        assertEq(_balanceOf(tokenIn, maker), AMOUNT_IN - 1);
        assertEq(_balanceOf(tokenIn, taker), 0);
        assertEq(_balanceOf(tokenOut, taker), TAKER_BALANCE, "refunded in full");
        assertEq(_balanceOf(tokenOut, maker), 0);
        // the order is consumed either way: an encrypted outcome cannot gate storage
        assertTrue(settlement.orderConsumed(maker, settlement.hashOrder(order)));
    }

    function test_movesNothingWhenTakerUnderfunded() public {
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) =
            _setupOrder(MAKER_BALANCE, AMOUNT_OUT - 1, AMOUNT_IN, AMOUNT_OUT);

        _fill(taker, order, sig);

        assertFalse(_outcomeAs(_outcomeHandle(), TAKER_PK));
        assertEq(_balanceOf(tokenIn, maker), MAKER_BALANCE);
        assertEq(_balanceOf(tokenIn, taker), 0);
        assertEq(_balanceOf(tokenOut, taker), AMOUNT_OUT - 1);
    }

    function test_movesNothingWhenTakerPushesAnotherOrdersAmountOut() public {
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) =
            _setupOrder(MAKER_BALANCE, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);

        // A second registration against the same tokenOut for a cheaper leg. The taker has ACL
        // access and so does the token, so the push is authorized -- FHE.eq against this order's
        // amountOut is the only thing between the taker and a discount.
        address[] memory takers = new address[](1);
        takers[0] = taker;
        (, bytes32 cheapHandleOut) = _register(takers, AMOUNT_IN, 1);

        _fillWithHandle(taker, cheapHandleOut, order, sig);

        assertFalse(_outcomeAs(_outcomeHandle(), TAKER_PK));
        assertEq(_balanceOf(tokenIn, taker), 0);
        assertEq(_balanceOf(tokenOut, taker), TAKER_BALANCE);
        assertEq(_balanceOf(tokenIn, maker), MAKER_BALANCE);
    }

    function test_movesMakerLegForZeroAmountOrder() public {
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) =
            _setupOrder(MAKER_BALANCE, TAKER_BALANCE, AMOUNT_IN, 0);

        _fill(taker, order, sig);

        // A signed zero is taken as intentional: the taker pays nothing and still receives amountIn.
        assertTrue(_outcomeAs(_outcomeHandle(), TAKER_PK));
        assertEq(_balanceOf(tokenIn, maker), MAKER_BALANCE - AMOUNT_IN);
        assertEq(_balanceOf(tokenIn, taker), AMOUNT_IN);
        assertEq(_balanceOf(tokenOut, taker), TAKER_BALANCE);
        assertEq(_balanceOf(tokenOut, maker), 0);
    }

    function test_revertsWholeTransactionWhenOperatorMissing() public {
        tokenIn.mint(maker, MAKER_BALANCE);
        tokenOut.mint(taker, TAKER_BALANCE);
        address[] memory takers = new address[](1);
        takers[0] = taker;
        (bytes32 handleIn, bytes32 handleOut) = _register(takers, AMOUNT_IN, AMOUNT_OUT);
        ConfidentialOTCSettlement.Order memory order = _order(handleIn, handleOut, address(0), 1);
        bytes memory sig = _sign(MAKER_PK, order);

        vm.expectRevert(abi.encodeWithSelector(ERC7984.ERC7984UnauthorizedSpender.selector, maker, address(settlement)));
        _fill(taker, order, sig);

        // the taker keeps everything: the push is rolled back with the transaction
        assertEq(_balanceOf(tokenOut, taker), TAKER_BALANCE);
        assertFalse(settlement.orderConsumed(maker, settlement.hashOrder(order)));
    }

    function test_makerCanReSignSameHandlesAfterFailedFill() public {
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) =
            _setupOrder(AMOUNT_IN - 1, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);

        _fill(taker, order, sig);
        assertFalse(_outcomeAs(_outcomeHandle(), TAKER_PK));

        // top the maker up, then re-sign with a fresh salt only: no new registration, no new
        // encryption, because the handles and their ACL grants persist.
        tokenIn.mint(maker, 1);
        ConfidentialOTCSettlement.Order memory reOrder = _order(order.amountIn, order.amountOut, address(0), 2);
        _fill(taker, reOrder, _sign(MAKER_PK, reOrder));

        assertTrue(_outcomeAs(_outcomeHandle(), TAKER_PK));
        assertEq(_balanceOf(tokenIn, taker), AMOUNT_IN);
    }

    /// @dev Pins {hashOrder} against a value computed independently off-chain (viem's `hashStruct`
    /// and `cast keccak` agree on it). The front end derives this hash locally to read
    /// `orderConsumed` and to cancel, so a change to the Order struct or its typehash must fail here
    /// rather than silently breaking cancellation.
    function test_hashOrderMatchesTheOffChainStructHash() public view {
        ConfidentialOTCSettlement.Order memory order = ConfidentialOTCSettlement.Order({
            maker: 0x1111111111111111111111111111111111111111,
            taker: address(0),
            tokenIn: 0x2222222222222222222222222222222222222222,
            tokenOut: 0x3333333333333333333333333333333333333333,
            amountIn: 0x4444444444444444444444444444444444444444444444444444444444444444,
            amountOut: 0x5555555555555555555555555555555555555555555555555555555555555555,
            salt: 7,
            deadline: 99
        });

        assertEq(
            settlement.hashOrder(order),
            0x7ce6b84391fce650f89f56d7acdc8ee09cbec65b3072918cab0569abdf2de7f2,
            "struct hash drifted from the off-chain definition"
        );
    }

    // -------------------------------------------------------------------------------------
    // authorization
    // -------------------------------------------------------------------------------------

    function test_rejectsFillerWithAccessToOnlyOneHandle() public {
        tokenIn.mint(maker, MAKER_BALANCE);
        tokenOut.mint(taker, TAKER_BALANCE);
        _grantOperator();

        (bytes32 handleIn, bytes32 handleOut) = _register(new address[](0), AMOUNT_IN, AMOUNT_OUT);

        // Granted straight on the ACL, which is the path that exists in production: ACL.allow is
        // public to anyone holding access. amountOut only -- enough for the token to accept the push,
        // not enough to be eligible.
        vm.prank(maker);
        _acl.allow(handleOut, taker);

        ConfidentialOTCSettlement.Order memory order = _order(handleIn, handleOut, address(0), 1);
        bytes memory sig = _sign(MAKER_PK, order);

        assertFalse(settlement.canFill(order, taker));
        vm.expectRevert(abi.encodeWithSelector(ConfidentialOTCSettlement.NotEligible.selector, taker));
        _fill(taker, order, sig);
    }

    function test_rejectsOperatorNotGrantedOnThisOrder() public {
        tokenIn.mint(maker, MAKER_BALANCE);
        tokenOut.mint(taker, TAKER_BALANCE);
        _grantOperator();

        address[] memory onlyOutsider = new address[](1);
        onlyOutsider[0] = outsider;
        (bytes32 aIn, bytes32 aOut) = _register(onlyOutsider, AMOUNT_IN, AMOUNT_OUT);

        // A second order against the same tokenOut, which the taker *is* granted on.
        address[] memory onlyTaker = new address[](1);
        onlyTaker[0] = taker;
        (, bytes32 bOut) = _register(onlyTaker, AMOUNT_IN, AMOUNT_OUT);

        ConfidentialOTCSettlement.Order memory orderA = _order(aIn, aOut, address(0), 1);
        bytes memory sig = _sign(MAKER_PK, orderA);

        // The push is authorized because the taker holds B's handle, but order A's handles are not
        // theirs, so eligibility fails.
        vm.expectRevert(abi.encodeWithSelector(ConfidentialOTCSettlement.NotEligible.selector, taker));
        _fillWithHandle(taker, bOut, orderA, sig);
    }

    /// @dev The `takers` argument to registerAmounts is a seed, not a closed allowlist. Pinned as a
    /// test so that is never mistaken for access control: see docs/confidential-otc.md §5.
    function test_granteeCanExtendAccessOutOfBand() public {
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) =
            _setupOrder(MAKER_BALANCE, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);
        tokenOut.mint(outsider, TAKER_BALANCE);

        assertFalse(settlement.canFill(order, outsider));

        // The maker granted only the taker -- who can nonetheless widen the set permanently, without
        // the maker and without this contract in the call path.
        vm.startPrank(taker);
        _acl.allow(order.amountIn, outsider);
        _acl.allow(order.amountOut, outsider);
        vm.stopPrank();

        assertTrue(settlement.canFill(order, outsider));

        _fill(outsider, order, sig);
        assertTrue(_outcomeAs(_outcomeHandle(), OUTSIDER_PK));
        assertEq(_balanceOf(tokenIn, outsider), AMOUNT_IN);
    }

    function test_rejectsFillerWhoIsNotTheNamedTaker() public {
        address[] memory takers = new address[](2);
        takers[0] = taker;
        takers[1] = outsider; // both can read the terms
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) = _setupOrderWith(
            MAKER_BALANCE,
            TAKER_BALANCE,
            AMOUNT_IN,
            AMOUNT_OUT,
            takers,
            taker,
            /* only one can fill */
            MAKER_PK
        );
        tokenOut.mint(outsider, TAKER_BALANCE);

        assertFalse(settlement.canFill(order, outsider));
        vm.expectRevert(abi.encodeWithSelector(ConfidentialOTCSettlement.NotTaker.selector, taker, outsider));
        _fill(outsider, order, sig);
    }

    function test_rejectsMakerFillingOwnOrder() public {
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) =
            _setupOrder(MAKER_BALANCE, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);
        tokenOut.mint(maker, TAKER_BALANCE);

        assertFalse(settlement.canFill(order, maker));
        vm.expectRevert(ConfidentialOTCSettlement.SelfFill.selector);
        _fill(maker, order, sig);
    }

    function test_rejectsSignatureFromAnyoneButMaker() public {
        address[] memory takers = new address[](1);
        takers[0] = taker;
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) = _setupOrderWith(
            MAKER_BALANCE,
            TAKER_BALANCE,
            AMOUNT_IN,
            AMOUNT_OUT,
            takers,
            address(0),
            OUTSIDER_PK /* wrong signer */
        );

        vm.expectRevert(ConfidentialOTCSettlement.InvalidSignature.selector);
        _fill(taker, order, sig);
    }

    function test_rejectsMutatedOrder() public {
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) =
            _setupOrder(MAKER_BALANCE, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);

        order.deadline += 1;
        vm.expectRevert(ConfidentialOTCSettlement.InvalidSignature.selector);
        _fill(taker, order, sig);
    }

    function test_rejectsReplayedOrder() public {
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) =
            _setupOrder(MAKER_BALANCE, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);

        _fill(taker, order, sig);

        vm.expectRevert(
            abi.encodeWithSelector(ConfidentialOTCSettlement.OrderConsumed.selector, settlement.hashOrder(order))
        );
        _fill(taker, order, sig);
    }

    function test_rejectsExpiredOrder() public {
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) =
            _setupOrder(MAKER_BALANCE, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);

        vm.warp(order.deadline + 1);

        assertFalse(settlement.canFill(order, taker));
        vm.expectRevert(abi.encodeWithSelector(ConfidentialOTCSettlement.OrderExpired.selector, order.deadline));
        _fill(taker, order, sig);
    }

    function test_rejectsSameTokenOnBothLegs() public {
        (ConfidentialOTCSettlement.Order memory order,) =
            _setupOrder(MAKER_BALANCE, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);

        order.tokenIn = address(tokenOut);
        bytes memory sig = _sign(MAKER_PK, order);

        assertFalse(settlement.canFill(order, taker));
        vm.expectRevert(abi.encodeWithSelector(ConfidentialOTCSettlement.SameToken.selector, address(tokenOut)));
        _fill(taker, order, sig);
    }

    function test_rejectsCallbackFromWrongToken() public {
        (ConfidentialOTCSettlement.Order memory order,) =
            _setupOrder(MAKER_BALANCE, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);

        // the order names a third token; the push still arrives from tokenOut
        ERC7984Mock other = new ERC7984Mock("Confidential C", "cC", "");
        order.tokenOut = address(other);
        bytes memory sig = _sign(MAKER_PK, order);

        vm.expectRevert(
            abi.encodeWithSelector(ConfidentialOTCSettlement.WrongToken.selector, address(other), address(tokenOut))
        );
        _fill(taker, order, sig);
    }

    function test_rejectsDirectCallToTransferHook() public {
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) =
            _setupOrder(MAKER_BALANCE, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);

        vm.prank(taker);
        vm.expectRevert(abi.encodeWithSelector(ConfidentialOTCSettlement.WrongToken.selector, address(tokenOut), taker));
        settlement.onConfidentialTransferReceived(taker, taker, euint64.wrap(order.amountOut), abi.encode(order, sig));
    }

    function test_rejectsOrderWithUnregisteredHandle() public {
        (ConfidentialOTCSettlement.Order memory order,) =
            _setupOrder(MAKER_BALANCE, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);

        // amountOut stays registered so the push itself is authorized; amountIn is fabricated.
        // Well-formedness is checked before taker eligibility, so this is UnregisteredHandle.
        order.amountIn = keccak256("not a handle");
        bytes memory sig = _sign(MAKER_PK, order);

        vm.expectRevert(ConfidentialOTCSettlement.UnregisteredHandle.selector);
        _fill(taker, order, sig);
    }

    function test_tokenStopsTakerPushingHandleItCannotAccess() public {
        tokenIn.mint(maker, MAKER_BALANCE);
        tokenOut.mint(taker, TAKER_BALANCE);
        _grantOperator();
        // nobody granted at registration
        (bytes32 handleIn, bytes32 handleOut) = _register(new address[](0), AMOUNT_IN, AMOUNT_OUT);
        ConfidentialOTCSettlement.Order memory order = _order(handleIn, handleOut, address(0), 1);
        bytes memory sig = _sign(MAKER_PK, order);

        // the token refuses before the hook runs: FHE.isAllowed(amount, msg.sender) fails
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC7984.ERC7984UnauthorizedUseOfEncryptedAmount.selector, euint64.wrap(handleOut), taker
            )
        );
        _fill(taker, order, sig);
    }

    // -------------------------------------------------------------------------------------
    // registration and cancellation
    // -------------------------------------------------------------------------------------

    function test_makerCanCancelByInvalidatingTheOrderHash() public {
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) =
            _setupOrder(MAKER_BALANCE, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);

        bytes32[] memory hashes = new bytes32[](1);
        hashes[0] = settlement.hashOrder(order);
        vm.prank(maker);
        settlement.invalidateOrders(hashes);

        assertTrue(settlement.orderConsumed(maker, hashes[0]));
        assertFalse(settlement.canFill(order, taker));
        vm.expectRevert(abi.encodeWithSelector(ConfidentialOTCSettlement.OrderConsumed.selector, hashes[0]));
        _fill(taker, order, sig);
    }

    // -------------------------------------------------------------------------------------
    // registration fee
    // -------------------------------------------------------------------------------------

    function test_chargesAndForwardsRegistrationFee() public {
        uint256 fee = 0.01 ether;
        vm.prank(owner);
        settlement.setMinRegistrationFee(fee);

        uint256[] memory values = new uint256[](2);
        values[0] = AMOUNT_IN;
        values[1] = AMOUNT_OUT;
        FheType[] memory types = new FheType[](2);
        types[0] = FheType.Uint64;
        types[1] = FheType.Uint64;
        (bytes32[] memory handles, bytes memory proof) = encrypt(values, types, maker, address(settlement));

        vm.prank(maker);
        vm.expectRevert(abi.encodeWithSelector(ConfidentialOTCSettlement.InsufficientFee.selector, fee));
        settlement.registerAmounts(
            address(tokenOut),
            new address[](0),
            externalEuint64.wrap(handles[0]),
            externalEuint64.wrap(handles[1]),
            proof
        );

        uint256 before = owner.balance;
        vm.deal(maker, fee);
        vm.prank(maker);
        settlement.registerAmounts{value: fee}(
            address(tokenOut),
            new address[](0),
            externalEuint64.wrap(handles[0]),
            externalEuint64.wrap(handles[1]),
            proof
        );
        assertEq(owner.balance, before + fee);
    }

    function test_onlyOwnerCanSetFee() public {
        vm.prank(maker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, maker));
        settlement.setMinRegistrationFee(1);
    }
}
