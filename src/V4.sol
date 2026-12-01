// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

struct PoolKey { address currency0; address currency1; uint24 fee; int24 tickSpacing; address hooks; }
struct SwapParams { bool zeroForOne; int256 amountSpecified; uint160 sqrtPriceLimitX96; }
struct ModifyLiquidityParams { int24 tickLower; int24 tickUpper; int256 liquidityDelta; bytes32 salt; }

interface IPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24);
    function modifyLiquidity(PoolKey memory key, ModifyLiquidityParams memory p, bytes calldata d) external returns (int256 callerDelta, int256 feesAccrued);
    function swap(PoolKey memory key, SwapParams memory p, bytes calldata d) external returns (int256 delta);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
    function mint(address to, uint256 id, uint256 amount) external;
    function burn(address from, uint256 id, uint256 amount) external;
    function balanceOf(address owner, uint256 id) external view returns (uint256);
    function updateDynamicLPFee(PoolKey memory key, uint24 fee) external;
    function extsload(bytes32 slot) external view returns (bytes32);
    function donate(PoolKey memory key, uint256 a, uint256 b, bytes calldata d) external returns (int256);
}

library V4 {
    uint24 internal constant DYNAMIC_FEE = 0x800000;
    uint160 internal constant MIN_LIMIT = 4295128740;

    function amount0(int256 d) internal pure returns (int128 a) { assembly ("memory-safe") { a := sar(128, d) } }
    function amount1(int256 d) internal pure returns (int128 a) { assembly ("memory-safe") { a := signextend(15, d) } }
    function id(PoolKey memory k) internal pure returns (bytes32) { return keccak256(abi.encode(k)); }

    /// Uniswap v4-core TickMath.getSqrtPriceAtTick (MIT)
    function sqrtPriceAtTick(int24 tick) internal pure returns (uint160) {
        unchecked {
            uint256 a = uint256(int256(tick < 0 ? -tick : tick));
            require(a <= 887272, "tick");
            uint256 p = a & 1 != 0 ? 0xfffcb933bd6fad37aa2d162d1a594001 : 0x100000000000000000000000000000000;
            if (a & 0x2 != 0) p = (p * 0xfff97272373d413259a46990580e213a) >> 128;
            if (a & 0x4 != 0) p = (p * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
            if (a & 0x8 != 0) p = (p * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
            if (a & 0x10 != 0) p = (p * 0xffcb9843d60f6159c9db58835c926644) >> 128;
            if (a & 0x20 != 0) p = (p * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
            if (a & 0x40 != 0) p = (p * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
            if (a & 0x80 != 0) p = (p * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
            if (a & 0x100 != 0) p = (p * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
            if (a & 0x200 != 0) p = (p * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
            if (a & 0x400 != 0) p = (p * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
            if (a & 0x800 != 0) p = (p * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
            if (a & 0x1000 != 0) p = (p * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
            if (a & 0x2000 != 0) p = (p * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
            if (a & 0x4000 != 0) p = (p * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
            if (a & 0x8000 != 0) p = (p * 0x31be135f97d08fd981231505542fcfa6) >> 128;
            if (a & 0x10000 != 0) p = (p * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
            if (a & 0x20000 != 0) p = (p * 0x5d6af8dedb81196699c329225ee604) >> 128;
            if (a & 0x40000 != 0) p = (p * 0x2216e584f5fa1ea926041bedfe98) >> 128;
            if (a & 0x80000 != 0) p = (p * 0x48a170391f7dc42444e8fa2) >> 128;
            if (tick > 0) p = type(uint256).max / p;
            return uint160((p + type(uint32).max) >> 32);
        }
    }
}
