// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {V4, IPoolManager, PoolKey, SwapParams} from "./V4.sol";

contract LaunchRouter is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    struct ExactIn { PoolKey key; bool zeroForOne; uint128 amountIn; uint128 minAmountOut; address recipient; uint256 deadline; }

    IPoolManager public immutable poolManager;
    uint160 private constant MIN = 4295128740;
    uint160 private constant MAX = 1461446703485210103287273052203988822378723970341;

    event Swapped(bytes32 indexed poolId, address indexed sender, address indexed recipient, bool zeroForOne, uint256 amountIn, uint256 amountOut);

    error Expired(uint256 deadline);
    error IncorrectValue();
    error InvalidRecipient();
    error NotPoolManager();
    error QuoteResult(uint256 amountOut);
    error RefundFailed();
    error TooLittleReceived(uint256 amountOut, uint256 minAmountOut);
    error UnexpectedRevert(bytes reason);
    error ZeroAddress();

    constructor(address pm) { poolManager = IPoolManager(pm); }

    receive() external payable { if (msg.sender != address(poolManager)) revert NotPoolManager(); }

    function swapExactIn(ExactIn calldata s) external payable nonReentrant returns (uint256 out) {
        if (block.timestamp > s.deadline) revert Expired(s.deadline);
        if (s.recipient == address(0)) revert ZeroAddress();
        if (s.recipient == address(this)) revert InvalidRecipient();
        address cIn = s.zeroForOne ? s.key.currency0 : s.key.currency1;
        if (msg.value != (cIn == address(0) ? s.amountIn : 0)) revert IncorrectValue();
        uint256 spent;
        (spent, out) = abi.decode(poolManager.unlock(abi.encode(false, msg.sender, s)), (uint256, uint256));
        if (out < s.minAmountOut) revert TooLittleReceived(out, s.minAmountOut);
        if (cIn == address(0) && spent < s.amountIn) {
            (bool ok,) = msg.sender.call{value: s.amountIn - spent}("");
            if (!ok) revert RefundFailed();
        }
        emit Swapped(V4.id(s.key), msg.sender, s.recipient, s.zeroForOne, spent, out);
    }

    function quoteExactIn(PoolKey calldata key, bool zeroForOne, uint128 amountIn) external returns (uint256) {
        ExactIn memory s = ExactIn(key, zeroForOne, amountIn, 0, address(0), 0);
        try poolManager.unlock(abi.encode(true, msg.sender, s)) { revert UnexpectedRevert(""); }
        catch (bytes memory r) {
            if (r.length == 36 && bytes4(r) == QuoteResult.selector) { uint256 v; assembly ("memory-safe") { v := mload(add(r, 36)) } return v; }
            revert UnexpectedRevert(r);
        }
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (bool quoting, address payer, ExactIn memory s) = abi.decode(data, (bool, address, ExactIn));
        int256 d = poolManager.swap(s.key, SwapParams(s.zeroForOne, -int256(uint256(s.amountIn)), s.zeroForOne ? MIN : MAX), "");
        (int128 a, int128 b) = s.zeroForOne ? (V4.amount0(d), V4.amount1(d)) : (V4.amount1(d), V4.amount0(d));
        uint256 out = b > 0 ? uint128(b) : 0;
        if (quoting) revert QuoteResult(out);
        uint256 spent = a < 0 ? uint128(-a) : 0;
        (address cIn, address cOut) = s.zeroForOne ? (s.key.currency0, s.key.currency1) : (s.key.currency1, s.key.currency0);
        if (spent != 0) {
            if (cIn == address(0)) poolManager.settle{value: spent}();
            else { poolManager.sync(cIn); IERC20(cIn).safeTransferFrom(payer, address(poolManager), spent); poolManager.settle(); }
        }
        if (out != 0) poolManager.take(cOut, s.recipient, out);
        return abi.encode(spent, out);
    }
}
