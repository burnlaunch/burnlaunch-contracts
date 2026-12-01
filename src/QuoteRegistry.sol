// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

contract QuoteRegistry is Ownable2Step {
    struct Quote { bool enabled; bool registered; uint8 decimals; int24 tickSpacing; string symbol; }

    uint8 public constant MIN_DECIMALS = 6;
    uint8 public constant MAX_DECIMALS = 18;

    mapping(address => Quote) private _quotes;
    address[] private _list;

    error NotAContract(address asset);
    error AlreadyRegistered(address asset);
    error DecimalsUnreadable(address asset);
    error DecimalsTooLow(address asset, uint256 decimals);
    error DecimalsTooHigh(address asset, uint256 decimals);
    error InvalidTickSpacing(int24 tickSpacing);
    error UnknownAsset(address asset);

    constructor(address owner_, string memory nativeSymbol, int24 nativeTickSpacing) Ownable(owner_) {
        _add(address(0), 18, nativeTickSpacing, nativeSymbol);
    }

    function register(address asset, int24 tickSpacing, string calldata symbol) external onlyOwner {
        if (asset.code.length == 0) revert NotAContract(asset);
        (bool ok, bytes memory r) = asset.staticcall(hex"313ce567");
        if (!ok || r.length != 32) revert DecimalsUnreadable(asset);
        uint256 d = abi.decode(r, (uint256));
        if (d < MIN_DECIMALS) revert DecimalsTooLow(asset, d);
        if (d > MAX_DECIMALS) revert DecimalsTooHigh(asset, d);
        if (_quotes[asset].registered) revert AlreadyRegistered(asset);
        _add(asset, uint8(d), tickSpacing, symbol);
    }

    function setEnabled(address asset, bool on) external onlyOwner {
        if (!_quotes[asset].registered) revert UnknownAsset(asset);
        _quotes[asset].enabled = on;
        emit QuoteEnabled(asset, on);
    }

    event QuoteRegistered(address indexed asset, uint8 decimals, int24 defaultTickSpacing, string symbol);
    event QuoteEnabled(address indexed asset, bool enabled);

    function _add(address asset, uint8 d, int24 tickSpacing, string memory symbol) private {
        if (tickSpacing < 1 || tickSpacing > 32_767) revert InvalidTickSpacing(tickSpacing);
        _quotes[asset] = Quote(true, true, d, tickSpacing, symbol);
        _list.push(asset);
        emit QuoteRegistered(asset, d, tickSpacing, symbol);
        emit QuoteEnabled(asset, true);
    }

    function get(address asset) external view returns (Quote memory q) { q = _quotes[asset]; if (!q.registered) revert UnknownAsset(asset); }
    function isEnabled(address asset) external view returns (bool) { return _quotes[asset].enabled; }
    function count() external view returns (uint256) { return _list.length; }
    function at(uint256 i) external view returns (address) { return _list[i]; }

    error OwnershipCannotBeRenounced();
    function renounceOwnership() public pure override { revert OwnershipCannotBeRenounced(); }
}
