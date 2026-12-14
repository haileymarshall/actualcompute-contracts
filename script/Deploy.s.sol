// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {ActualCompute} from "../src/ActualCompute.sol";
import {TestDollar} from "./TestDollar.sol";

/// Deploy the contract and allow ETH plus one payment token.
///   OWNER      platform owner (approves vaults and tokens, withdraws the 5% fee). Default: the deployer.
///   PAY_TOKEN  ERC-20 to price models in (e.g. USDG on Robinhood Chain). Unset: deploy a test dollar (testnets only).
///
///   forge script script/Deploy.s.sol --rpc-url robinhood_testnet --broadcast --private-key $DEPLOYER_KEY
contract Deploy is Script {
    function run() external {
        address owner = vm.envOr("OWNER", msg.sender);
        address token = vm.envOr("PAY_TOKEN", address(0));
        vm.startBroadcast();
        ActualCompute ac = new ActualCompute(msg.sender);
        if (token == address(0)) {
            require(block.chainid != 4663, "set PAY_TOKEN on mainnet");
            token = address(new TestDollar());
        }
        ac.setAllowedToken(token, true);
        ac.setAllowedToken(address(0), true); // ETH
        if (owner != msg.sender) ac.transferOwnership(owner); // the new owner calls acceptOwnership()
        vm.stopBroadcast();
        console.log("CONTRACT", address(ac));
        console.log("PAY_TOKEN", token);
    }
}
