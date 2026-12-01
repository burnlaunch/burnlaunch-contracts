// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

contract LaunchpadRegistry is Ownable2Step {
    bytes32 public constant FACTORY = "factory";
    bytes32 public constant LENS = "lens";
    bytes32 public constant ROUTER = "router";
    bytes32 public constant QUOTE_REGISTRY = "quoteRegistry";
    bytes32 public constant PROTOCOL_VAULT = "protocolVault";
    bytes32 public constant FEE_MARKET = "feeMarket";
    bytes32 public constant ROUTE_FILLER = "routeFiller";
    bytes32 public constant BUYBACK_FILLER = "buybackFiller";
    bytes32 public constant CUSTODIAN = "custodian";
    bytes32 public constant POOL_MANAGER = "poolManager";

    mapping(bytes32 key => address) public get;
    mapping(address => bool) public isKnownHook;
    address[] private _hooks;

    event AddressSet(bytes32 indexed key, address indexed previous, address indexed current);
    event HookAdded(address indexed hook);

    error HookAlreadyKnown(address hook);
    error OwnershipCannotBeRenounced();
    error ZeroAddress();

    constructor(address owner_) Ownable(owner_) {}

    function set(bytes32 key, address value) external onlyOwner {
        if (value == address(0)) revert ZeroAddress();
        emit AddressSet(key, get[key], value);
        get[key] = value;
    }

    function addHook(address hook) external onlyOwner {
        if (hook == address(0)) revert ZeroAddress();
        if (isKnownHook[hook]) revert HookAlreadyKnown(hook);
        isKnownHook[hook] = true;
        _hooks.push(hook);
        emit HookAdded(hook);
    }

    function hooks() external view returns (address[] memory) { return _hooks; }
    function renounceOwnership() public pure override { revert OwnershipCannotBeRenounced(); }
}
