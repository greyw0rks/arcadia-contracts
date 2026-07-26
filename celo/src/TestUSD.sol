// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Mintable stand-in for cUSD on testnets where the canonical token isn't easily fundable.
/// @dev Open `mint` is intentional — this is a testnet faucet token with no real value.
contract TestUSD is ERC20 {
    constructor() ERC20("Test cUSD", "cUSD") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}
