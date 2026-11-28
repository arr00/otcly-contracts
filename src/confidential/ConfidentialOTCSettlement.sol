// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {FHE, euint64, ebool, externalEuint64} from "@fhevm/solidity/lib/FHE.sol";
import {Impl} from "@fhevm/solidity/lib/Impl.sol";
import {ZamaEthereumConfig} from "@fhevm/solidity/config/ZamaConfig.sol";
import {IERC7984} from "@openzeppelin/confidential-contracts/interfaces/IERC7984.sol";
import {IERC7984Receiver} from "@openzeppelin/confidential-contracts/interfaces/IERC7984Receiver.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

/**
 * @title Confidential OTC settlement
 * @notice Atomic OTC settlement for ERC-7984 confidential tokens. Amounts are never plaintext:
 * an order references ciphertext handles that are readable only by the maker and the takers the
 * maker granted ACL access to.
 *
 * Flow:
 *  1. Maker calls `tokenIn.setOperator(this, until)` (once per token, amortized).
 *  2. Maker calls {registerAmounts} to mint the two amount handles and grant ACL access.
 *  3. Maker signs an {Order} off-chain (EIP-712). No gas, and re-signing after a failed fill is free.
 *  4. Taker calls `tokenOut.confidentialTransferAndCall(this, order.amountOut, abi.encode(order, sig))`,
 *     which lands in {onConfidentialTransferReceived}. No operator approval, no encryption, one transaction.
 *
 * Eligibility is the ACL: `order.taker == address(0)` lets any address with persistent access to both
 * handles fill; a non-zero `taker` narrows it to that address.
 *
 * Atomicity cannot come from reverts, because ERC-7984 transfers move zero instead of reverting on an
 * insufficient balance. Both legs are therefore routed through `FHE.select` on a single encrypted `ok`,
 * so either both move in full or neither moves. The outcome itself stays confidential; it is disclosed
 * to the maker and the taker via ACL so each can decrypt it off-chain.
 *
 * WARNING: while a maker has this contract set as an operator on a token, a bug here can move that
 * maker's entire balance of it. ERC-7984 has no capped allowance.
 *
 * NOTE: the maker chooses both token addresses. A malicious token can lie about `from` and `amount`
 * in the callback, so it can only affect orders whose maker named it -- the same trust assumption as
 * a malicious ERC-20 in the Permit2 flow.
 */
contract ConfidentialOTCSettlement is IERC7984Receiver, EIP712, Ownable, ReentrancyGuard, ZamaEthereumConfig {
    struct Order {
        // Order maker, pays `amountIn` of `tokenIn`.
        address maker;
        // Order taker. address(0) allows any address with ACL access to both handles.
        address taker;
        // ERC-7984 token the maker pays.
        address tokenIn;
        // ERC-7984 token the maker receives.
        address tokenOut;
        // euint64 handle for the amount the maker pays. Registered via {registerAmounts}.
        bytes32 amountIn;
        // euint64 handle for the amount the maker receives. Registered via {registerAmounts}.
        bytes32 amountOut;
        // Arbitrary value making this order unique. A salt, not a nonce: there is no ordering and no
        // counter, so a maker can have any number of orders outstanding and they settle in any order.
        uint256 salt;
        // Order deadline.
        uint256 deadline;
    }

    bytes32 public constant ORDER_TYPEHASH = keccak256(
        "Order(address maker,address taker,address tokenIn,address tokenOut,bytes32 amountIn,bytes32 amountOut,uint256 salt,uint256 deadline)"
    );

    /// @dev Consumed orders, by maker then order hash. Keyed on the maker as well as the hash -- which
    /// already commits to the maker -- so that {invalidateOrders} can take bare hashes and still only
    /// ever touch the caller's own orders.
    ///
    /// A bitmap would be the obvious structure for counter-style nonces, but these are salts: clients
    /// draw them at random, so every order lands in its own word and the packing never amortizes. One
    /// slot per order either way, and this spells the intent.
    mapping(address maker => mapping(bytes32 orderHash => bool)) private _consumed;

    /// @notice Minimum fee, in wei, to call {registerAmounts}. Forwarded to the owner. Zero by default.
    uint256 public minRegistrationFee;

    /// @notice Emitted when a maker registers a pair of amount handles.
    event AmountsRegistered(
        address indexed maker, address indexed tokenOut, euint64 amountIn, euint64 amountOut, address[] takers
    );
    /// @notice Emitted on every fill attempt. `orderHash` is the EIP-712 struct hash from {hashOrder}. `ok`
    /// is an ebool handle: whether the swap actually happened is confidential, and readable only by the
    /// maker and the taker.
    event ConfidentialOrderFilled(address indexed maker, address indexed taker, bytes32 indexed orderHash, ebool ok);
    /// @notice Emitted when a maker invalidates orders.
    event OrdersInvalidated(address indexed maker, bytes32[] orderHashes);
    /// @notice Emitted when the registration fee is set.
    event MinRegistrationFeeSet(uint256 minRegistrationFee);

    /// @notice Thrown when the callback is not from the order's `tokenOut`.
    error WrongToken(address expected, address actual);
    /// @notice Thrown when the order has expired.
    error OrderExpired(uint256 deadline);
    /// @notice Thrown when the maker tries to fill its own order.
    error SelfFill();
    /// @notice Thrown when the caller is not the order's named taker.
    error NotTaker(address taker, address actual);
    /// @notice Thrown when an open order is filled by an address without ACL access to both handles.
    error NotEligible(address account);
    /// @notice Thrown when the maker's signature is invalid.
    error InvalidSignature();
    /// @notice Thrown when this exact order has already been filled or invalidated.
    error OrderConsumed(bytes32 orderHash);
    /// @notice Thrown when `tokenIn` and `tokenOut` are the same token.
    error SameToken(address token);
    /// @notice Thrown when an order references a handle this contract has no ACL access to. Note this
    /// is about access, not provenance: a handle minted elsewhere works fine as long as someone granted
    /// this contract access to it, which anyone holding access can do directly on the ACL.
    error UnregisteredHandle();
    /// @notice Thrown when the registration fee is insufficient.
    error InsufficientFee(uint256 minRegistrationFee);
    /// @notice Thrown when the fee transfer to the owner fails.
    error FeeTransferFailed();

    constructor(address owner) EIP712("Otcly Confidential", "1") Ownable(owner) {}

    // -------------------------------------------------------------------------------------------
    // Maker: registration
    // -------------------------------------------------------------------------------------------

    /**
     * @notice Verify a maker's two encrypted amounts once, and grant the ACL access the rest of the
     * flow depends on. Must be called by the maker: the input proof is bound to (this, msg.sender),
     * so nobody else can submit it.
     *
     * Both handles come from a single `createEncryptedInput(settlement, maker).add64(in).add64(out)`,
     * so one `inputProof` covers both.
     *
     * The grant to `tokenOut` is required, not an optimization: the empty-proof branch of
     * `FHE.fromExternal` only checks and wraps, granting no ACL to the calling contract, so without
     * it the token cannot compute on the handle the taker pushes and the fill reverts inside the token.
     *
     * Handles and their ACL grants are permanent and reusable: a maker can sign any number of orders
     * against one registration, and re-sign for free after a failed fill. Note that this couples
     * eligibility -- granting a taker access to a handle makes them eligible for every open order
     * referencing it.
     *
     * @param tokenOut The ERC-7984 token the maker wants to receive.
     * @param takers Addresses allowed to read both amounts, and (for an open order) to fill it.
     * @param encAmountIn Encrypted amount the maker pays.
     * @param encAmountOut Encrypted amount the maker receives.
     * @param inputProof Proof covering both encrypted inputs.
     */
    function registerAmounts(
        address tokenOut,
        address[] calldata takers,
        externalEuint64 encAmountIn,
        externalEuint64 encAmountOut,
        bytes calldata inputProof
    ) external payable returns (euint64 handleIn, euint64 handleOut) {
        _collectFee();

        handleIn = FHE.fromExternal(encAmountIn, inputProof);
        handleOut = FHE.fromExternal(encAmountOut, inputProof);

        // This contract computes on both handles at fill time.
        FHE.allowThis(handleIn);
        FHE.allowThis(handleOut);
        // The maker reads its own terms back.
        FHE.allow(handleIn, msg.sender);
        FHE.allow(handleOut, msg.sender);
        // Required, and the reason `tokenOut` is a parameter: the taker pushes this handle into
        // `tokenOut`, which then runs FHE ops on it. Adopting an existing handle grants no ACL to
        // anyone, so without this the fill reverts inside the token with ACLNotAllowed.
        FHE.allow(handleOut, tokenOut);

        for (uint256 i; i < takers.length; ++i) {
            FHE.allow(handleIn, takers[i]);
            FHE.allow(handleOut, takers[i]);
        }

        emit AmountsRegistered(msg.sender, tokenOut, handleIn, handleOut, takers);
    }

    // -------------------------------------------------------------------------------------------
    // Maker: cancellation
    // -------------------------------------------------------------------------------------------

    /**
     * @notice Invalidate orders so they can no longer be filled, by {hashOrder} struct hash. Only
     * affects orders made by the caller, and invalidating an unknown hash is a harmless no-op.
     *
     * Takes a list so cancelling several costs one transaction; with random salts there is nothing to
     * pack, so each entry is its own storage slot regardless.
     */
    function invalidateOrders(bytes32[] calldata orderHashes) external {
        for (uint256 i; i < orderHashes.length; ++i) {
            _consumed[msg.sender][orderHashes[i]] = true;
        }
        emit OrdersInvalidated(msg.sender, orderHashes);
    }

    // -------------------------------------------------------------------------------------------
    // Taker: fill
    // -------------------------------------------------------------------------------------------

    /**
     * @notice Settlement entrypoint, reached by the taker calling
     * `tokenOut.confidentialTransferAndCall(this, order.amountOut, abi.encode(order, makerSig))` -- the
     * euint64 overload, which makes the token itself require `FHE.isAllowed(amountOut, taker)`.
     *
     * Returns an encrypted bool. Returning false makes `tokenOut` refund the taker's deposit, which is
     * how the taker's leg is unwound. That refund is best-effort on the token's side: it works only
     * because `fwd` below is gated on the same `ok` that is returned, so in the failing case this
     * contract still holds the deposit. Changing one without the other strands the taker's funds.
     *
     * @param operator Whoever initiated the token transfer. The token already required
     * `FHE.isAllowed(amount, operator)` before calling this, and eligibility is checked against it.
     * @param from The payer, i.e. the taker: debited `amountOut`, credited `amountIn`. Equals
     * `operator` unless a third party moved the funds via `confidentialTransferFromAndCall`.
     * @param amount The amount actually received: either zero or the full amount the taker pushed.
     * @param data abi.encode(Order, makerSignature).
     */
    function onConfidentialTransferReceived(address operator, address from, euint64 amount, bytes calldata data)
        external
        override
        nonReentrant
        returns (ebool)
    {
        (Order memory order, bytes memory makerSignature) = abi.decode(data, (Order, bytes));

        require(msg.sender == order.tokenOut, WrongToken(order.tokenOut, msg.sender));
        require(order.tokenIn != order.tokenOut, SameToken(order.tokenIn));
        require(block.timestamp <= order.deadline, OrderExpired(order.deadline));
        // The maker holds ACL access to its own handles, so it would otherwise pass the ACL check.
        require(from != order.maker, SelfFill());

        // Adopt the registered handles directly.
        //
        // Deliberately NOT via `FHE.fromExternal(handle, hex"")`: that path checks
        // `isAllowed(handle, msg.sender)`, and msg.sender here is `tokenOut` (it is calling this
        // hook), not this contract -- so it would test the token's ACL rather than ours and revert on
        // `amountIn`, which the token has no reason to be allowed on. The ACL check below is what
        // that branch would have done on our behalf; the coprocessor then enforces our own ACL on
        // every operation that follows.
        //
        // That branch also checks the handle's FHE type, which `Impl.checkHandleType` would reproduce
        // -- but it does not exist in @fhevm/solidity 0.11.1. It is not load-bearing here: the only
        // handles this contract is ever granted persistent access to are the euint64 pair minted by
        // {registerAmounts} and the ebool outcomes of past fills, and passing an ebool handle where a
        // euint64 is expected is rejected by the coprocessor on operand type anyway. Restore the
        // explicit check if this moves to 0.13.
        require(
            Impl.isAllowed(order.amountIn, address(this)) && Impl.isAllowed(order.amountOut, address(this)),
            UnregisteredHandle()
        );

        euint64 wantOut = euint64.wrap(order.amountOut);
        euint64 wantIn = euint64.wrap(order.amountIn);

        // An explicit counterparty binds `from`: that is the account debited and credited, so naming a
        // taker is the only way to constrain who ends up on the other side of the trade.
        //
        // An open order instead defers to the ACL, checked against `operator` -- the account that
        // actually initiated the push, and the one the token already validated. WARNING: this is
        // disclosure, not authorization. `ACL.allow` is public to anyone holding access, so any grantee
        // can extend the set permanently without the maker; see docs/confidential-otc.md §5.
        if (order.taker != address(0)) {
            require(from == order.taker, NotTaker(order.taker, from));
        } else {
            require(
                Impl.isAllowed(order.amountIn, operator) && Impl.isAllowed(order.amountOut, operator),
                NotEligible(operator)
            );
        }

        // The order's identity is its EIP-712 struct hash; the domain-separated digest below is only
        // what the maker's wallet signed.
        bytes32 orderHash = _hashOrder(order);
        require(
            SignatureChecker.isValidSignatureNow(order.maker, _hashTypedDataV4(orderHash), makerSignature),
            InvalidSignature()
        );
        // Consumed whether or not the swap goes through: `ok` is encrypted, so storage cannot be gated
        // on it. A failed fill therefore costs the maker a re-signature -- free, since the handles and
        // their grants persist, and only the salt has to change. See docs/confidential-otc.md §5.
        _consumeOrder(order.maker, orderHash);

        // The taker pushed exactly `amountOut`. A signed zero is taken as intentional: the maker's leg
        // then moves and the maker receives nothing.
        ebool okOut = FHE.eq(amount, wantOut);

        // Maker's leg, straight to the taker, zeroed if the taker's leg already failed.
        euint64 sendIn = FHE.select(okOut, wantIn, FHE.asEuint64(0));
        FHE.allowTransient(sendIn, order.tokenIn);
        euint64 gotIn = IERC7984(order.tokenIn).confidentialTransferFrom(order.maker, from, sendIn);

        // Full settlement: the taker paid in full and the maker's balance covered its leg.
        ebool ok = FHE.and(okOut, FHE.eq(gotIn, wantIn));

        // Forward the taker's deposit to the maker. Must stay gated on the same `ok` that is returned.
        euint64 fwd = FHE.select(ok, amount, FHE.asEuint64(0));
        FHE.allowTransient(fwd, order.tokenOut);
        IERC7984(order.tokenOut).confidentialTransfer(order.maker, fwd);

        // Both sides can decrypt the outcome off-chain; the token needs it for its refund select.
        // allowThis keeps the handle durably paired with this contract, which is what a front end
        // passes to userDecrypt alongside it.
        FHE.allowThis(ok);
        FHE.allow(ok, order.maker);
        FHE.allow(ok, from);
        FHE.allowTransient(ok, msg.sender);

        emit ConfidentialOrderFilled(order.maker, from, orderHash, ok);
        return ok;
    }

    // -------------------------------------------------------------------------------------------
    // Views
    // -------------------------------------------------------------------------------------------

    /// @notice The EIP-712 struct hash of `order` -- `keccak256(ORDER_TYPEHASH, ...)`, without the domain
    /// separator. This is the order's identity: the key for {orderConsumed} and {invalidateOrders}, and
    /// the `orderHash` in {ConfidentialOrderFilled}. The digest a maker's wallet signs wraps this in the
    /// EIP-712 domain, which is an internal detail of signature verification.
    function hashOrder(Order calldata order) external pure returns (bytes32) {
        return _hashOrder(order);
    }

    /// @notice Whether `maker`'s order with this {hashOrder} struct hash has been filled or invalidated.
    /// The struct hash carries no domain separator, so uniqueness rests on the mapping being keyed by
    /// maker and living in this contract on this chain.
    function orderConsumed(address maker, bytes32 orderHash) public view returns (bool) {
        return _consumed[maker][orderHash];
    }

    /**
     * @notice Everything about an order's fillability that is public knowledge: deadline, whether it has
     * been consumed, taker eligibility and token sanity. Front-end preflight.
     *
     * Balances are confidential, so this cannot say whether either side is funded -- in particular a
     * taker cannot tell whether the maker's balance covers its leg.
     *
     * `account` is the address that will submit the fill, matching the operator-keyed ACL check.
     */
    function canFill(Order calldata order, address account) external view returns (bool) {
        if (block.timestamp > order.deadline) return false;
        if (orderConsumed(order.maker, _hashOrder(order))) return false;
        if (order.tokenIn == order.tokenOut) return false;
        if (account == order.maker) return false;
        if (order.taker != address(0)) return account == order.taker;
        return Impl.isAllowed(order.amountIn, account) && Impl.isAllowed(order.amountOut, account);
    }

    // -------------------------------------------------------------------------------------------
    // Owner
    // -------------------------------------------------------------------------------------------

    /**
     * @notice Set the minimum fee for {registerAmounts}.
     *
     * NOTE: registration is the only place in this flow a fee can be charged --
     * `confidentialTransferAndCall` is not payable and would not forward value to the callback, so a
     * taker-paid fee is not possible without a second, operator-based fill entrypoint.
     *
     * WARNING: as with the Permit2 settlement, an owner that rejects ETH transfers can make
     * {registerAmounts} revert for any non-zero fee.
     */
    function setMinRegistrationFee(uint256 newMinRegistrationFee) external onlyOwner {
        minRegistrationFee = newMinRegistrationFee;
        emit MinRegistrationFeeSet(newMinRegistrationFee);
    }

    // -------------------------------------------------------------------------------------------
    // Internal
    // -------------------------------------------------------------------------------------------

    function _hashOrder(Order memory order) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                ORDER_TYPEHASH,
                order.maker,
                order.taker,
                order.tokenIn,
                order.tokenOut,
                order.amountIn,
                order.amountOut,
                order.salt,
                order.deadline
            )
        );
    }

    function _consumeOrder(address maker, bytes32 orderHash) internal {
        require(!_consumed[maker][orderHash], OrderConsumed(orderHash));
        _consumed[maker][orderHash] = true;
    }

    function _collectFee() internal {
        uint256 fee = minRegistrationFee;
        if (fee != 0) {
            require(msg.value >= fee, InsufficientFee(fee));
        }
        if (msg.value != 0) {
            (bool success,) = owner().call{value: msg.value}("");
            require(success, FeeTransferFailed());
        }
    }
}
