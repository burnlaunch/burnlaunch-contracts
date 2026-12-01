// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {PoolKey} from "./V4.sol";
import {FillerBase, IFeeMarketTake} from "./RouteFiller.sol";

interface IFeeMarketView {
    struct Market { address sell; uint8 kind; uint8 lane; bool paused; bool halted; uint32 halfLife; uint16 bumpBps; uint16 floorBps; uint32 maxAge; uint32 fallHalfLife; uint40 startedAt; uint40 anchorAt; uint64 level; uint48 epoch; uint256 anchor; address want; }
    function vault() external view returns (address);
    function isReporter(address who) external view returns (bool);
    function market(bytes32 id) external view returns (Market memory);
}
interface IVaultLanes {
    struct Lane { address to; address want; bool converts; uint16 shareBps; uint16 floorBps; }
    function laneAt(uint256 lane) external view returns (Lane memory);
}
interface ILaunchTokenPool { function hook() external view returns (address); function poolId() external view returns (bytes32); }
interface IHookKey { function poolKey(bytes32 id) external view returns (PoolKey memory); }
interface IBurner { function burn() external returns (uint256, uint256); }

/// Fills the buyback's sales: buys the launchpad token in its own pool and has the burner burn it.
contract BuybackFiller is FillerBase {
    using SafeERC20 for IERC20;

    address public immutable vault;

    event Bought(bytes32 indexed market, uint256 amount, uint256 owe, uint256 out, address to);
    error NotReporter();

    constructor(address poolManager_, address market_) FillerBase(market_, poolManager_) {
        vault = IFeeMarketView(market_).vault();
    }

    function fill(bytes32 id, uint256 maxAmount, PoolKey[] calldata head, uint256 minRate, uint256 deadline)
        external returns (uint256 amount, uint256 owe)
    {
        if (!IFeeMarketView(market).isReporter(msg.sender)) revert NotReporter();
        IFeeMarketView.Market memory m = IFeeMarketView(market).market(id);
        address to = IVaultLanes(vault).laneAt(m.lane).to;
        (amount, owe) = IFeeMarketTake(market).take(id, maxAmount, type(uint256).max, address(this), deadline, abi.encode(head, minRate, to));
        IBurner(to).burn();
    }

    function onTake(bytes32 id, address sold, uint256 amount, address paidIn, uint256 owe, bytes calldata data) external {
        if (msg.sender != market) revert NotMarket();
        (PoolKey[] memory head, uint256 minRate, address to) = abi.decode(data, (PoolKey[], uint256, address));
        address hook = ILaunchTokenPool(paidIn).hook();
        PoolKey memory last = IHookKey(hook).poolKey(ILaunchTokenPool(paidIn).poolId());
        PoolKey[] memory route = new PoolKey[](head.length + 1);
        for (uint256 i; i < head.length; ++i) route[i] = head[i];
        route[head.length] = last;
        uint256 out = _route(route, sold, amount, paidIn, minRate, owe);
        IERC20(paidIn).forceApprove(market, owe);
        uint256 surplus = out - owe;
        if (surplus != 0) IERC20(paidIn).safeTransfer(to, surplus);
        emit Bought(id, amount, owe, out, to);
    }
}
