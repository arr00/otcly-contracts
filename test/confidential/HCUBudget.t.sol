// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {IHCULimit} from "forge-fhevm/generated/interfaces/IHCULimit.sol";
import {hcuLimitAdd} from "forge-fhevm/fhevm-host/addresses/FHEVMHostAddresses.sol";
import {ConfidentialOTCBase} from "./ConfidentialOTCBase.t.sol";
import {ConfidentialOTCSettlement} from "../../src/confidential/ConfidentialOTCSettlement.sol";

/**
 * @dev Phase 0 of docs/confidential-otc.md: does the fill fit the per-transaction HCU budget?
 *
 * Unlike an after-the-fact cost model, forge-fhevm deploys the real HCULimit host contract, so both
 * the global cap and the sequential-depth guard are *enforced* here: a fill over either budget
 * reverts rather than reporting a number. `disableHCUDepthLimit()` is deliberately not called, so
 * the depth guard is live for every test in this repo.
 *
 * The global figure is read from HCULimit's block meter, diffed across the fill. Run with -vv to see
 * the numbers.
 */
contract HCUBudgetTest is ConfidentialOTCBase {
    IHCULimit internal hcu = IHCULimit(hcuLimitAdd);

    /// @dev Measured global HCU for one fill, success or failure alike. Pinned so a change in the
    /// FHE path shows up as a budget diff rather than drifting silently.
    ///
    /// Was 3,079,352 -- a figure independently reproduced by the Hardhat plugin's cost model before
    /// this suite was ported to Foundry -- until the zero-amount guard was dropped, which removed an
    /// `ne` and an `and` for 143,032.
    uint256 internal constant FILL_HCU = 2_936_320;

    function test_fillFitsTheHCUBudget() public {
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) =
            _setupOrder(MAKER_BALANCE, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);

        (, uint48 before) = hcu.getBlockMeter();
        _fill(taker, order, sig);
        (, uint48 afterFill) = hcu.getBlockMeter();

        uint256 fillHCU = uint256(afterFill - before);

        emit log_named_uint("fill global HCU", fillHCU);
        emit log_named_uint("max HCU per tx", uint256(hcu.getMaxHCUPerTx()));
        emit log_named_uint("max HCU depth per tx", uint256(hcu.getMaxHCUDepthPerTx()));

        assertEq(fillHCU, FILL_HCU, "fill HCU moved; re-measure and update FILL_HCU");
        assertLt(fillHCU, uint256(hcu.getMaxHCUPerTx()), "fill exceeds per-transaction HCU cap");
        assertTrue(_outcomeAs(_outcomeHandle(), TAKER_PK), "fill should have settled");
    }

    /// @dev A failed fill runs the same branchless FHE path, so it costs the same. Equal cost is the
    /// privacy property: neither HCU nor gas reveals whether the swap happened.
    ///
    /// Compared against the pinned constant rather than against a second fill in this fixture --
    /// HCU does depend on whether a recipient's balance handle already exists (FHESafeMath branches
    /// on `isInitialized`), so two fills in one fixture differ by ~96 HCU for reasons unrelated to
    /// the outcome.
    function test_failedFillCostsTheSameAsSuccessfulOne() public {
        (ConfidentialOTCSettlement.Order memory order, bytes memory sig) =
            _setupOrder(AMOUNT_IN - 1, TAKER_BALANCE, AMOUNT_IN, AMOUNT_OUT);

        (, uint48 before) = hcu.getBlockMeter();
        _fill(taker, order, sig);
        (, uint48 afterFill) = hcu.getBlockMeter();
        uint256 failureHCU = uint256(afterFill - before);

        emit log_named_uint("failed fill HCU", failureHCU);
        assertFalse(_outcomeAs(_outcomeHandle(), TAKER_PK), "fill should have failed");
        assertEq(failureHCU, FILL_HCU, "a failed fill must cost exactly what a successful one costs");
    }
}
