// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {FhevmTest} from "forge-fhevm/FhevmTest.sol";
import {FheType} from "forge-fhevm/fhevm-host/contracts/shared/FheType.sol";
import {euint64, ebool, externalEuint64} from "encrypted-types/EncryptedTypes.sol";
import {Vm} from "forge-std/Vm.sol";
import {ConfidentialOTCSettlement} from "../../src/confidential/ConfidentialOTCSettlement.sol";
import {ERC7984Mock} from "../../src/confidential/mocks/ERC7984Mock.sol";

/// @dev Fixture and helpers shared by the confidential settlement tests.
abstract contract ConfidentialOTCBase is FhevmTest {
    uint256 internal constant MAKER_PK = 0xA11CE;
    uint256 internal constant TAKER_PK = 0xB0B;
    uint256 internal constant OUTSIDER_PK = 0xC0FFEE;

    uint64 internal constant AMOUNT_IN = 1_000;
    uint64 internal constant AMOUNT_OUT = 2_500;
    uint64 internal constant MAKER_BALANCE = 5_000;
    uint64 internal constant TAKER_BALANCE = 9_000;

    address internal owner = address(0xFEE);
    address internal maker;
    address internal taker;
    address internal outsider;

    ERC7984Mock internal tokenIn;
    ERC7984Mock internal tokenOut;
    ConfidentialOTCSettlement internal settlement;

    uint256 internal deadline;

    function setUp() public virtual override {
        super.setUp();

        maker = vm.addr(MAKER_PK);
        taker = vm.addr(TAKER_PK);
        outsider = vm.addr(OUTSIDER_PK);

        tokenIn = new ERC7984Mock("Confidential A", "cA", "");
        tokenOut = new ERC7984Mock("Confidential B", "cB", "");
        settlement = new ConfidentialOTCSettlement(owner);

        deadline = block.timestamp + 3600;
    }

    // ---------------------------------------------------------------------------------------
    // maker side
    // ---------------------------------------------------------------------------------------

    function _grantOperator() internal {
        vm.prank(maker);
        tokenIn.setOperator(address(settlement), uint48(deadline));
    }

    /// @dev One batched encrypted input (two add64s, one proof) -> registerAmounts, as the maker.
    function _register(address[] memory takers, uint64 amountIn, uint64 amountOut)
        internal
        returns (bytes32 handleIn, bytes32 handleOut)
    {
        uint256[] memory values = new uint256[](2);
        values[0] = amountIn;
        values[1] = amountOut;

        FheType[] memory types = new FheType[](2);
        types[0] = FheType.Uint64;
        types[1] = FheType.Uint64;

        (bytes32[] memory handles, bytes memory inputProof) = encrypt(values, types, maker, address(settlement));

        vm.prank(maker);
        (euint64 encIn, euint64 encOut) = settlement.registerAmounts(
            address(tokenOut), takers, externalEuint64.wrap(handles[0]), externalEuint64.wrap(handles[1]), inputProof
        );
        handleIn = euint64.unwrap(encIn);
        handleOut = euint64.unwrap(encOut);
    }

    function _order(bytes32 handleIn, bytes32 handleOut, address namedTaker, uint256 salt)
        internal
        view
        returns (ConfidentialOTCSettlement.Order memory)
    {
        return ConfidentialOTCSettlement.Order({
            maker: maker,
            taker: namedTaker,
            tokenIn: address(tokenIn),
            tokenOut: address(tokenOut),
            amountIn: handleIn,
            amountOut: handleOut,
            salt: salt,
            deadline: deadline
        });
    }

    /// @dev The digest a maker's wallet signs: the EIP-712 domain separator wrapped around the struct
    /// hash that {ConfidentialOTCSettlement-hashOrder} returns. Built here rather than read off the
    /// contract, so the domain itself is covered by these tests.
    function _digest(bytes32 structHash) internal view returns (bytes32) {
        bytes32 domainSeparator = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes("Otcly Confidential")),
                keccak256(bytes("1")),
                block.chainid,
                address(settlement)
            )
        );
        return keccak256(abi.encodePacked(hex"1901", domainSeparator, structHash));
    }

    function _sign(uint256 pk, ConfidentialOTCSettlement.Order memory order) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, _digest(settlement.hashOrder(order)));
        return abi.encodePacked(r, s, v);
    }

    /// @dev The whole maker setup: balances, operator, registration, signature.
    function _setupOrder(uint64 makerBalance, uint64 takerBalance, uint64 amountIn, uint64 amountOut)
        internal
        returns (ConfidentialOTCSettlement.Order memory order, bytes memory signature)
    {
        address[] memory takers = new address[](1);
        takers[0] = taker;
        return _setupOrderWith(makerBalance, takerBalance, amountIn, amountOut, takers, address(0), MAKER_PK);
    }

    function _setupOrderWith(
        uint64 makerBalance,
        uint64 takerBalance,
        uint64 amountIn,
        uint64 amountOut,
        address[] memory takers,
        address namedTaker,
        uint256 signerPk
    ) internal returns (ConfidentialOTCSettlement.Order memory order, bytes memory signature) {
        if (makerBalance > 0) tokenIn.mint(maker, makerBalance);
        if (takerBalance > 0) tokenOut.mint(taker, takerBalance);
        _grantOperator();
        (bytes32 handleIn, bytes32 handleOut) = _register(takers, amountIn, amountOut);
        order = _order(handleIn, handleOut, namedTaker, 1);
        signature = _sign(signerPk, order);
    }

    // ---------------------------------------------------------------------------------------
    // taker side
    // ---------------------------------------------------------------------------------------

    /// @dev The fill: one transaction, on the token, no operator grant and no encryption.
    function _fill(address filler, ConfidentialOTCSettlement.Order memory order, bytes memory signature) internal {
        vm.prank(filler);
        tokenOut.confidentialTransferAndCall(
            address(settlement), euint64.wrap(order.amountOut), abi.encode(order, signature)
        );
    }

    function _fillWithHandle(
        address filler,
        bytes32 pushedHandle,
        ConfidentialOTCSettlement.Order memory order,
        bytes memory signature
    ) internal {
        vm.prank(filler);
        tokenOut.confidentialTransferAndCall(
            address(settlement), euint64.wrap(pushedHandle), abi.encode(order, signature)
        );
    }

    // ---------------------------------------------------------------------------------------
    // assertions
    // ---------------------------------------------------------------------------------------

    /// @dev An account that never held a balance has a zero handle, which is not decryptable.
    function _balanceOf(ERC7984Mock token, address account) internal returns (uint64) {
        euint64 handle = token.confidentialBalanceOf(account);
        if (euint64.unwrap(handle) == bytes32(0)) return 0;
        return decrypt(handle);
    }

    /// @dev The `ok` handle from the fill's ConfidentialOrderFilled event.
    function _outcomeHandle() internal returns (bytes32) {
        Vm.Log[] memory logs = getRecordedLogs();
        bytes32 topic = keccak256("ConfidentialOrderFilled(address,address,bytes32,bytes32)");
        for (uint256 i = logs.length; i > 0; --i) {
            Vm.Log memory log = logs[i - 1];
            if (log.emitter == address(settlement) && log.topics.length > 0 && log.topics[0] == topic) {
                return abi.decode(log.data, (bytes32));
            }
        }
        revert("no ConfidentialOrderFilled event");
    }

    /// @dev Decrypt the outcome as one of the two parties, through the real ACL + EIP-712 path.
    function _outcomeAs(bytes32 okHandle, uint256 partyPk) internal returns (bool) {
        bytes memory sig = signUserDecrypt(partyPk, address(settlement));
        return userDecrypt(okHandle, vm.addr(partyPk), address(settlement), sig) != 0;
    }
}
