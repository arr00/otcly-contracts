// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import {Test} from "forge-std/Test.sol";
import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";
import {Permit2} from "permit2/src/Permit2.sol";

contract Permit2Test is Test {
    IPermit2 public permit2;

    function setUp() public virtual {
        permit2 = IPermit2(address(new Permit2()));
    }
}
