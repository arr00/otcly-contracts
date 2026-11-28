# OTCLY

[![codecov](https://codecov.io/github/arr00/otc-contracts/graph/badge.svg?token=O9FAFXVJSL)](https://codecov.io/github/arr00/otc-contracts)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Atomic, non-custodial over-the-counter (OTC) token settlement built on [Permit2](https://github.com/Uniswap/permit2). Live at [Otcly.com](https://www.otcly.com).

## Overview

Otcly lets a maker and a taker swap two ERC-20 tokens in a single atomic transaction. The contract **never takes custody of funds** and holds **no lingering approvals** — every transfer is executed through Permit2 against a signature provided at fill time.

- **Maker** signs a Permit2 *witness* signature that authorizes transferring `amountIn` of `tokenIn`, with the full order parameters bound into the witness.
- **Taker** signs a standard Permit2 signature authorizing transferring `amountOut` of `tokenOut`, and submits the fill transaction.
- On `fillOrder`, the maker's `tokenIn` is sent to the taker and the taker's `tokenOut` is sent to the maker in one transaction. If either transfer fails, the whole fill reverts.

Because order parameters are encoded into the maker's witness and verified by Permit2 (which supports ERC-1271 for smart-contract signers), the maker's intent cannot be altered by the taker or any relayer.

## How it works

1. The maker constructs an `Order` and signs it as a Permit2 `permitWitnessTransferFrom` witness using `ORDER_TYPEHASH` / `WITNESS_TYPE_STRING`.
2. The taker signs a Permit2 `permitTransferFrom` for the `tokenOut` leg.
3. The taker calls `fillOrder(...)`, optionally attaching ETH as a fee.

```solidity
struct Order {
    address maker;     // Order maker
    address taker;     // Order taker. address(0) allows any taker.
    address tokenIn;   // ERC-20 the maker pays
    address tokenOut;  // ERC-20 the maker receives
    uint256 amountIn;  // Amount of tokenIn the maker pays
    uint256 amountOut; // Amount of tokenOut the maker receives
    uint256 nonce;     // Order and Permit2 nonce
    uint256 deadline;  // Order and Permit2 deadline
}
```

### Fees

The owner can set a `minFee` via `setMinFee`. When a fee is required, the taker must attach at least `minFee` wei as `msg.value`.

## Contracts

| Contract | Description |
| --- | --- |
| [`src/OTCSettlement.sol`](src/OTCSettlement.sol) | Main settlement contract. |
| [`src/helpers/SignatureTransferHelper.sol`](src/helpers/SignatureTransferHelper.sol) | Thin wrappers around Permit2's `permitTransferFrom` and `permitWitnessTransferFrom`. |
| [`src/confidential/ConfidentialOTCSettlement.sol`](src/confidential/ConfidentialOTCSettlement.sol) | Confidential-token (ERC-7984 / Zama FHEVM) settlement. **Unaudited and not deployed on any chain.** Separate from the Permit2 path above, which it does not modify. |

## Notes & warnings

- The owner can cause `fillOrder` calls to revert by rejecting ETH transfers.
- The contract may not behave as expected with non-standard ERC-20s, such as fee-on-transfer or rebasing tokens.

## Development

This is a [Foundry](https://book.getfoundry.sh/) project.

```sh
# Install dependencies (soldeer, pinned in soldeer.lock)
forge soldeer install

# Build
forge build

# Test
forge test

# Format
forge fmt

# Coverage
forge coverage --ir-minimum --report lcov
```

## License

[MIT](LICENSE)
