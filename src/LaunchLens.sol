// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {PoolKey, V4} from "./V4.sol";

struct LensPoolConfig {
    uint24 totalFeePips; uint24 lpFeePips; uint24 protocolFeePips; bool exists; bool quoteIsCurrency0; bool liquiditySealed; bool seeded; bool feeLocked;
    uint40 earlyBuyFeeUntil; int24 graduationTick; int24 lpLineTick; LensStage stage; uint32 lpCrossedAt; uint16 lpHeldSeconds;
    uint24 totalFeeMinPips; uint24 totalFeeMaxPips; address liquidityPolicy; int24 seedTickLower; int24 seedTickUpper;
    uint24 earlyBuyFeeStartPips; uint32 earlyBuyFeeWindow; uint128 seedLiquidity; address recipient;
}
enum LensStage { Below, Crossed, Graduated, LpCrossed, LpActive }
struct LensLaunchConfig {
    uint256 moduleSetId; address quote; uint256 baseSupply; int24 tickSpacing; int24 startTick; uint24 graduationTicks; uint24 lpLineTicks;
    uint24 totalFeePips; uint24 totalFeeMinPips; uint24 protocolFeePips; uint24 lpFeePips; uint24 earlyBuyFeeStartPips; uint32 earlyBuyFeeWindow;
    address liquidityPolicy; bool liquiditySealed; uint32 streamDuration; uint16 pushBountyBps; uint128 pushFloor; bool enabled; bool exists;
}
interface ILensHook {
    function poolManager() external view returns (address);
    function poolKey(bytes32) external view returns (PoolKey memory);
    function poolConfig(bytes32) external view returns (LensPoolConfig memory);
    function lpLineHold() external view returns (uint16);
    function currentBuyFeeRate(bytes32) external view returns (uint256);
    function pendingCreator(bytes32) external view returns (uint256);
    function pendingProtocol(bytes32) external view returns (uint256);
    function tab(bytes32) external view returns (uint256);
    function recipientOf(bytes32) external view returns (address);
}
interface ILensToken {
    function hook() external view returns (address);
    function poolId() external view returns (bytes32);
    function rewardAsset() external view returns (address);
    function eligibleSupply() external view returns (uint256);
    function streaming() external view returns (uint256, uint256, uint256);
    function periodFinish() external view returns (uint64);
    function totalRewardsReceived() external view returns (uint256);
    function totalRewardsClaimed() external view returns (uint256);
    function earned(address) external view returns (uint256);
}
interface ILensPm {
    function extsload(bytes32) external view returns (bytes32);
    function extsload(bytes32, uint256) external view returns (bytes32[] memory);
}
interface ILensFactory { function getConfig(uint256) external view returns (LensLaunchConfig memory); }

/// Stateless reads over the hook, the pool manager, a token and the factory.
contract LaunchLens {
    using Math for uint256;

    struct Seed { int24 tickLower; int24 tickUpper; uint128 liquidity; }
    struct PoolView {
        PoolKey key; LensPoolConfig config; uint160 sqrtPriceX96; int24 tick; uint24 poolLpFee; uint128 activeLiquidity;
        uint24 totalFee; uint24 lpFee; uint24 protocolFee; uint24 creatorFee; uint256 effectiveTotalFee; uint24 buyFee; uint256 buyEffectiveTotalFee;
        uint24 coreProtocolFeeZeroForOne; uint24 coreProtocolFeeOneForZero; uint256 pendingCreator; uint256 tab; uint256 harvestableQuote; uint256 harvestableToken;
        uint256 pendingProtocol; uint256 graduationProgressBps; uint256 lpLineProgressBps; uint256 lpLineHeldSeconds; uint256 lpLineHoldSeconds;
    }
    struct RewardView {
        address asset; bool directlyRouted; uint256 eligibleSupply; uint256 streamingRemaining; uint256 streamingPerSecond; uint64 periodFinish;
        uint256 parked; uint256 totalReceived; uint256 totalClaimed; uint256 claimableFromVenue; uint256 earned;
    }

    uint256 private constant PIPS = 1_000_000;

    error InvalidStartTick(int24 startTick);
    error InvalidTickSpacing(int24 tickSpacing);
    error SeedLiquidityAboveTickCap(uint128 liquidity, uint128 cap);
    error SeedLiquidityZero();
    error SupplyNotWholeCoins(uint256 supply);
    error SupplyOutOfRange(uint256 supply);
    error TickOutOfRange(int256 tick);
    error UnknownPool();
    error InvalidTick(int24 tick);
    error SafeCastOverflow();

    function tokenView(address token) external view returns (PoolView memory) {
        return poolView(ILensToken(token).hook(), ILensToken(token).poolId());
    }

    function poolView(address hook, bytes32 poolId) public view returns (PoolView memory v) {
        ILensPm pm = ILensPm(ILensHook(hook).poolManager());
        v.key = ILensHook(hook).poolKey(poolId);
        v.config = ILensHook(hook).poolConfig(poolId);
        _slot0(pm, poolId, v);
        (v.totalFee, v.lpFee, v.protocolFee, v.creatorFee, v.effectiveTotalFee) = feeBreakdown(hook, poolId);
        v.buyFee = uint24(ILensHook(hook).currentBuyFeeRate(poolId));
        v.buyEffectiveTotalFee = _effective(v.buyFee, v.lpFee);
        v.pendingCreator = ILensHook(hook).pendingCreator(poolId);
        v.pendingProtocol = ILensHook(hook).pendingProtocol(poolId);
        v.tab = ILensHook(hook).tab(poolId);
        (v.harvestableQuote, v.harvestableToken) = seedHarvestable(hook, poolId);
        v.graduationProgressBps = graduationProgress(hook, poolId);
        v.lpLineProgressBps = lpLineProgress(hook, poolId);
        (v.lpLineHeldSeconds, v.lpLineHoldSeconds) = lpLineHeld(hook, poolId);
    }

    function feeBreakdown(address hook, bytes32 poolId) public view returns (uint24 total, uint24 lp, uint24 protocol, uint24 creator, uint256 effectiveTotal) {
        LensPoolConfig memory c = ILensHook(hook).poolConfig(poolId);
        if (!c.exists) revert UnknownPool();
        total = c.totalFeePips;
        (uint256 held, uint256 hold) = lpLineHeld(hook, poolId);
        bool on = c.stage == LensStage.LpActive || (c.stage == LensStage.LpCrossed && held == hold);
        if (!on && c.stage == LensStage.Crossed && hold == 0) on = _progress(hook, poolId, c, c.lpLineTick) == 10_000;
        if (on) lp = c.lpFeePips;
        protocol = c.protocolFeePips;
        creator = total - lp - protocol;
        effectiveTotal = _effective(total, lp);
    }

    function buyFeeSchedule(address hook, bytes32 poolId) external view returns (uint24 startPips, uint24 endPips, uint40 startsAt, uint40 endsAt, uint24 nowPips) {
        LensPoolConfig memory c = ILensHook(hook).poolConfig(poolId);
        if (!c.exists) revert UnknownPool();
        if (c.earlyBuyFeeWindow == 0) return (0, 0, 0, 0, 0);
        startPips = c.earlyBuyFeeStartPips;
        endPips = c.totalFeePips;
        startsAt = c.earlyBuyFeeUntil - c.earlyBuyFeeWindow;
        endsAt = c.earlyBuyFeeUntil;
        nowPips = uint24(ILensHook(hook).currentBuyFeeRate(poolId));
    }

    function creatorClaimable(address hook, bytes32 poolId) public view returns (uint256) {
        (uint256 q,) = seedHarvestable(hook, poolId);
        return ILensHook(hook).tab(poolId) + ILensHook(hook).pendingCreator(poolId) + q;
    }

    function seedHarvestable(address hook, bytes32 poolId) public view returns (uint256 quote, uint256 token) {
        LensPoolConfig memory c = ILensHook(hook).poolConfig(poolId);
        if (!c.seeded) return (0, 0);
        ILensPm pm = ILensPm(ILensHook(hook).poolManager());
        (uint256 a0, uint256 a1) = _fees(pm, hook, poolId, c.seedTickLower, c.seedTickUpper);
        return c.quoteIsCurrency0 ? (a0, a1) : (a1, a0);
    }

    function graduationProgress(address hook, bytes32 poolId) public view returns (uint256) {
        LensPoolConfig memory c = ILensHook(hook).poolConfig(poolId);
        if (c.stage != LensStage.Below) return 10_000;
        return _progress(hook, poolId, c, c.graduationTick);
    }

    function lpLineProgress(address hook, bytes32 poolId) public view returns (uint256) {
        LensPoolConfig memory c = ILensHook(hook).poolConfig(poolId);
        if (c.stage == LensStage.LpCrossed || c.stage == LensStage.LpActive) return 10_000;
        return _progress(hook, poolId, c, c.lpLineTick);
    }

    function lpLineHeld(address hook, bytes32 poolId) public view returns (uint256 held, uint256 hold) {
        LensPoolConfig memory c = ILensHook(hook).poolConfig(poolId);
        hold = ILensHook(hook).lpLineHold();
        if (c.stage == LensStage.LpActive) return (hold, hold);
        held = c.lpHeldSeconds;
        if (c.stage == LensStage.LpCrossed && block.timestamp > c.lpCrossedAt) held += block.timestamp - c.lpCrossedAt;
        if (held > hold) held = hold;
    }

    function rewardView(address token, address holder) external view returns (RewardView memory v) {
        ILensToken t = ILensToken(token);
        address hook = t.hook();
        bytes32 id = t.poolId();
        v.asset = t.rewardAsset();
        v.directlyRouted = ILensHook(hook).recipientOf(id) == token;
        v.eligibleSupply = t.eligibleSupply();
        (v.streamingRemaining, v.streamingPerSecond, v.parked) = t.streaming();
        v.periodFinish = t.periodFinish();
        v.totalReceived = t.totalRewardsReceived();
        v.totalClaimed = t.totalRewardsClaimed();
        if (v.directlyRouted) v.claimableFromVenue = creatorClaimable(hook, id);
        v.earned = t.earned(holder);
    }

    function earnedMany(address token, address[] calldata holders) external view returns (uint256[] memory amounts) {
        amounts = new uint256[](holders.length);
        for (uint256 i; i < holders.length; ++i) amounts[i] = ILensToken(token).earned(holders[i]);
    }

    function seedPreview(address factory, uint256 configId, uint256 supply) external view returns (int24 startTick, Seed memory seed) {
        LensLaunchConfig memory c = ILensFactory(factory).getConfig(configId);
        if (supply == 0) supply = c.baseSupply;
        startTick = _startTick(supply, c.baseSupply, c.startTick, c.tickSpacing);
        _checkMirrored(-startTick, c.tickSpacing, supply);
        seed = _seed(startTick, c.tickSpacing, supply);
    }

    // ---- internals ----

    function _effective(uint24 total, uint24 lp) private pure returns (uint256) {
        uint256 h = total - lp;
        return h + lp - h * lp / PIPS;
    }

    function _poolSlot(bytes32 id) private pure returns (bytes32) { return keccak256(abi.encodePacked(id, bytes32(uint256(6)))); }
    function _off(bytes32 s, uint256 n) private pure returns (bytes32) { return bytes32(uint256(s) + n); }

    function _slot0(ILensPm pm, bytes32 id, PoolView memory v) private view {
        bytes32 s = _poolSlot(id);
        uint256 d = uint256(pm.extsload(s));
        v.sqrtPriceX96 = uint160(d);
        v.tick = int24(uint24(d >> 160));
        uint24 p = uint24(d >> 184);
        v.poolLpFee = uint24(d >> 208);
        v.coreProtocolFeeZeroForOne = p & 0xfff;
        v.coreProtocolFeeOneForZero = p >> 12;
        v.activeLiquidity = uint128(uint256(pm.extsload(_off(s, 3))));
    }

    function _fees(ILensPm pm, address owner, bytes32 id, int24 lo, int24 up) private view returns (uint256 a0, uint256 a1) {
        bytes32 s = _poolSlot(id);
        bytes32[] memory p = pm.extsload(keccak256(abi.encodePacked(keccak256(abi.encodePacked(owner, lo, up, bytes32(0))), _off(s, 6))), 3);
        (uint256 g0, uint256 g1) = _inside(pm, s, lo, up);
        unchecked {
            uint256 l = uint128(uint256(p[0]));
            a0 = (g0 - uint256(p[1])).mulDiv(l, 1 << 128);
            a1 = (g1 - uint256(p[2])).mulDiv(l, 1 << 128);
        }
    }

    function _inside(ILensPm pm, bytes32 s, int24 lo, int24 up) private view returns (uint256 g0, uint256 g1) {
        bytes32[] memory g = pm.extsload(_off(s, 1), 2);
        bytes32[] memory a = _tickOut(pm, s, lo);
        bytes32[] memory b = _tickOut(pm, s, up);
        int24 tick = int24(uint24(uint256(pm.extsload(s)) >> 160));
        unchecked {
            if (tick < lo) { g0 = uint256(a[0]) - uint256(b[0]); g1 = uint256(a[1]) - uint256(b[1]); }
            else if (tick >= up) { g0 = uint256(b[0]) - uint256(a[0]); g1 = uint256(b[1]) - uint256(a[1]); }
            else { g0 = uint256(g[0]) - uint256(a[0]) - uint256(b[0]); g1 = uint256(g[1]) - uint256(a[1]) - uint256(b[1]); }
        }
    }

    function _tickOut(ILensPm pm, bytes32 s, int24 t) private view returns (bytes32[] memory) {
        return pm.extsload(_off(keccak256(abi.encodePacked(int256(t), _off(s, 4))), 1), 2);
    }

    function _progress(address hook, bytes32 id, LensPoolConfig memory c, int24 line) private view returns (uint256) {
        if (!c.seeded) return 0;
        uint256 price = uint160(uint256(ILensPm(ILensHook(hook).poolManager()).extsload(_poolSlot(id))));
        uint256 goal = _price(line < -887_272 ? int24(-887_272) : line > 887_272 ? int24(887_272) : line);
        if (!c.quoteIsCurrency0) {
            uint256 from = _price(c.seedTickLower);
            if (price <= from) return 0;
            if (price >= goal) return 10_000;
            return Math.mulDiv(price - from, 10_000, goal - from);
        }
        uint256 start = _price(c.seedTickUpper);
        if (price >= start) return 0;
        if (price <= goal) return 10_000;
        return Math.mulDiv(Math.mulDiv(start - price, goal, price), 10_000, start - goal);
    }

    function _price(int24 t) private pure returns (uint160) {
        if (t < -887_272 || t > 887_272) revert InvalidTick(t);
        return V4.sqrtPriceAtTick(t);
    }

    /// the seed when the quote is currency0: one-sided below the opening tick
    function _seed(int24 startTick, int24 ts, uint256 supply) private pure returns (Seed memory s) {
        int24 edge = _edge(startTick, ts);
        if (startTick <= -edge || startTick > edge || startTick >= 887_272) revert InvalidStartTick(startTick);
        uint256 l = supply.mulDiv(1 << 96, uint256(_price(startTick)) - _price(-edge));
        s = Seed(-edge, startTick, _capped(l, ts));
    }

    /// the same opening mirrored, for a token that sorts first
    function _checkMirrored(int24 startTick, int24 ts, uint256 supply) private pure {
        int24 edge = _edge(startTick, ts);
        if (startTick < -edge || startTick >= edge) revert InvalidStartTick(startTick);
        uint256 a = _price(startTick);
        uint256 b = _price(edge);
        _capped(supply.mulDiv(a.mulDiv(b, 1 << 96), b - a), ts);
    }

    function _edge(int24 startTick, int24 ts) private pure returns (int24) {
        if (ts < 1 || ts > 32_767) revert InvalidTickSpacing(ts);
        if (startTick % ts != 0) revert InvalidStartTick(startTick);
        return (887_272 / ts) * ts;
    }

    function _capped(uint256 l, int24 ts) private pure returns (uint128) {
        if (l > type(uint128).max) revert SafeCastOverflow();
        if (l == 0) revert SeedLiquidityZero();
        uint256 cap = type(uint128).max / uint256(int256(887_272 / ts + (887_272 + ts - 1) / ts + 1));
        if (l > cap) revert SeedLiquidityAboveTickCap(uint128(l), uint128(cap));
        return uint128(l);
    }

    /// log(supply / base) / log(1.0001), rounded to the tick spacing
    function _startTick(uint256 supply, uint256 base, int24 start, int24 ts) private pure returns (int24) {
        if (supply < 1e27 || supply > 1e33) revert SupplyOutOfRange(supply);
        if (supply % 1e18 != 0) revert SupplyNotWholeCoins(supply);
        if (base == 0) revert SupplyOutOfRange(base);
        if (supply == base) return start;
        int256 x = ((_log2X64(supply) - _log2X64(base)) * 0x1b13d180eb8b72000000) >> 64;
        x += int256(start) << 64;
        int256 tsX = int256(ts) << 64;
        int256 t = (x >= 0 ? (x + tsX / 2) / tsX : -((tsX / 2 - x) / tsX)) * ts;
        if (t < type(int24).min || t > type(int24).max) revert TickOutOfRange(t);
        return int24(t);
    }

    function _log2X64(uint256 x) private pure returns (int256) {
        uint256 n = Math.log2(x);
        uint256 r = n << 64;
        uint256 y = n >= 64 ? x >> (n - 64) : x << (64 - n);
        if (y != 1 << 64) {
            for (uint256 bit = 1 << 63; bit != 0; bit >>= 1) {
                y = (y * y) >> 64;
                if (y >= 1 << 65) { r += bit; y >>= 1; }
            }
        }
        return int256(r);
    }
}
