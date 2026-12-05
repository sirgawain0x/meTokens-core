// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.9;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IB20Asset} from "../interfaces/IB20Asset.sol";

/// @title Mock B20 Tokenized Stock (8 decimals + ERC-8056 Multiplier + Reg S Policy)
/// @notice Simulates Coinbase Tokenized Stocks on Base (e.g. AAPLc, NVDAc) for testing.
contract MockB20Asset is ERC20, IB20Asset {
    uint256 public constant override WAD_PRECISION = 1e18;

    uint8 private _decimals;
    uint256 private _multiplier;
    mapping(address => bool) public blocked;

    constructor(
        string memory name_,
        string memory symbol_,
        uint8 decimals_
    ) ERC20(name_, symbol_) {
        _decimals = decimals_;
        _multiplier = WAD_PRECISION;
    }

    function decimals() public view override(ERC20, IB20Asset) returns (uint8) {
        return _decimals;
    }

    function multiplier() external view override returns (uint256) {
        return _multiplier;
    }

    function uiMultiplier() external view override returns (uint256) {
        return _multiplier;
    }

    function scaledBalanceOf(address account)
        external
        view
        override
        returns (uint256)
    {
        return (balanceOf(account) * _multiplier) / WAD_PRECISION;
    }

    function balanceOfUI(address account)
        external
        view
        override
        returns (uint256)
    {
        return (balanceOf(account) * _multiplier) / WAD_PRECISION;
    }

    function setMultiplier(uint256 newMultiplier) external {
        require(newMultiplier > 0, "multiplier == 0");
        _multiplier = newMultiplier;
    }

    function setBlocked(address account, bool isBlocked) external {
        blocked[account] = isBlocked;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _beforeTokenTransfer(
        address from,
        address to,
        uint256 amount
    ) internal override {
        super._beforeTokenTransfer(from, to, amount);
        require(!blocked[from] && !blocked[to], "B20: compliance blocked");
    }
}
