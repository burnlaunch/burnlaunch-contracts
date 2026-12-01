// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPoolManager, PoolKey, SwapParams, V4} from "./V4.sol";

interface IFeeMarketTake {
    function take(bytes32 id, uint256 maxAmount, uint256 maxPrice, address recipient, uint256 deadline, bytes calldata data)
        external payable returns (uint256 amount, uint256 owe);
    function payNative() external payable;
}

/// Swaps a fee sale's lot along v4 pools, pays the sale and sends what is left to surplusTo, in one transaction.
abstract contract FillerBase {
    using SafeERC20 for IERC20;

    uint256 public constant PRICE_ONE = 1e36;
    uint160 internal constant MIN_LIMIT = 4295128740;
    uint160 internal constant MAX_LIMIT = 1461446703485210103287273052203988822378723970341;

    address public immutable market;
    address public immutable poolManager;

    error NotInPool(address currency);
    error NotMarket();
    error NotPoolManager();
    error PartialFill(uint256 hop, uint256 filled, uint256 amount);
    error ShortRoute(uint256 out, uint256 needed);
    error UnexpectedNative();
    error WrongEnd(address end, address paidIn);
    error SafeCastOverflow();

    constructor(address market_, address poolManager_) {
        market = market_;
        poolManager = poolManager_;
    }

    receive() external payable {
        if (msg.sender != poolManager && msg.sender != market) revert UnexpectedNative();
    }

    function _route(PoolKey[] memory route, address sold, uint256 amount, address paidIn, uint256 minRate, uint256 owe)
        internal returns (uint256 out)
    {
        out = abi.decode(IPoolManager(poolManager).unlock(abi.encode(route, sold, amount, paidIn)), (uint256));
        uint256 needed = Math.mulDiv(amount, minRate, PRICE_ONE, Math.Rounding.Ceil);
        if (needed < owe) needed = owe;
        if (out < needed) revert ShortRoute(out, needed);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != poolManager) revert NotPoolManager();
        (PoolKey[] memory route, address c, uint256 amount, address paidIn) = abi.decode(data, (PoolKey[], address, uint256, address));
        address sold = c;
        uint256 a = amount;
        for (uint256 i; i < route.length; ++i) {
            bool zfo = c == route[i].currency0;
            if (!zfo && c != route[i].currency1) revert NotInPool(c);
            if (a > uint256(type(int256).max)) revert SafeCastOverflow();
            int256 d = IPoolManager(poolManager).swap(route[i], SwapParams(zfo, -int256(a), zfo ? MIN_LIMIT : MAX_LIMIT), "");
            int128 inD = zfo ? V4.amount0(d) : V4.amount1(d);
            int128 outD = zfo ? V4.amount1(d) : V4.amount0(d);
            uint256 filled = uint256(uint128(-inD));
            if (filled != a) revert PartialFill(i, filled, a);
            a = uint256(uint128(outD));
            c = zfo ? route[i].currency1 : route[i].currency0;
        }
        if (c != paidIn) revert WrongEnd(c, paidIn);
        if (sold == address(0)) {
            IPoolManager(poolManager).settle{value: amount}();
        } else {
            IPoolManager(poolManager).sync(sold);
            IERC20(sold).safeTransfer(poolManager, amount);
            IPoolManager(poolManager).settle();
        }
        IPoolManager(poolManager).take(c, address(this), a);
        return abi.encode(a);
    }

    function _pay(address currency, address to, uint256 amount) internal {
        if (currency == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert NativeTransferFailed();
        } else {
            IERC20(currency).safeTransfer(to, amount);
        }
    }

    error NativeTransferFailed();
}

contract RouteFiller is FillerBase {
    using SafeERC20 for IERC20;

    event Filled(bytes32 indexed market, uint256 amount, uint256 owe, uint256 out, address surplusTo);
    error InvalidRecipient();

    constructor(address poolManager_, address market_) FillerBase(market_, poolManager_) {}

    function fill(bytes32 id, uint256 maxAmount, uint256 maxPrice, PoolKey[] calldata route, uint256 minRate, address surplusTo, uint256 deadline)
        external returns (uint256 amount, uint256 owe)
    {
        if (surplusTo == address(0) || surplusTo == address(this)) revert InvalidRecipient();
        return IFeeMarketTake(market).take(id, maxAmount, maxPrice, address(this), deadline, abi.encode(route, minRate, surplusTo));
    }

    function onTake(bytes32 id, address sold, uint256 amount, address paidIn, uint256 owe, bytes calldata data) external {
        if (msg.sender != market) revert NotMarket();
        (PoolKey[] memory route, uint256 minRate, address surplusTo) = abi.decode(data, (PoolKey[], uint256, address));
        uint256 out = _route(route, sold, amount, paidIn, minRate, owe);
        if (paidIn == address(0)) IFeeMarketTake(market).payNative{value: owe}();
        else IERC20(paidIn).forceApprove(market, owe);
        uint256 surplus = out - owe;
        if (surplus != 0) _pay(paidIn, surplusTo, surplus);
        emit Filled(id, amount, owe, out, surplusTo);
    }
}
