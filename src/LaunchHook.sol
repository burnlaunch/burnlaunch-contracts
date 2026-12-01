// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {V4, IPoolManager, PoolKey, SwapParams, ModifyLiquidityParams} from "./V4.sol";

interface IBurn { function burn(uint256) external; }
interface ILiquidityPolicy { function allowed(address sender, PoolKey calldata key, ModifyLiquidityParams calldata p, bytes calldata d) external view returns (bool); }

contract LaunchHook is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using Math for uint256;

    enum Stage { Below, Crossed, Graduated, LpCrossed, LpActive }
    struct Registration {
        address recipient; address quote; uint24 totalFeePips; uint24 totalFeeMinPips; uint24 protocolFeePips; uint24 lpFeePips; bool feeLocked;
        uint24 earlyBuyFeeStartPips; uint32 earlyBuyFeeWindow; address liquidityPolicy; bool liquiditySealed; uint24 graduationTicks; uint24 lpLineTicks;
    }
    struct PoolConfig {
        uint24 totalFeePips; uint24 lpFeePips; uint24 protocolFeePips; bool exists; bool quoteIsCurrency0; bool liquiditySealed; bool seeded; bool feeLocked;
        uint40 earlyBuyFeeUntil; int24 graduationTick; int24 lpLineTick; Stage stage; uint32 lpCrossedAt; uint16 lpHeldSeconds;
        uint24 totalFeeMinPips; uint24 totalFeeMaxPips; address liquidityPolicy; int24 seedTickLower; int24 seedTickUpper;
        uint24 earlyBuyFeeStartPips; uint32 earlyBuyFeeWindow; uint128 seedLiquidity; address recipient;
    }
    struct Pending { uint128 creator; uint128 protocol; }
    struct Permissions {
        bool beforeInitialize; bool afterInitialize; bool beforeAddLiquidity; bool afterAddLiquidity; bool beforeRemoveLiquidity; bool afterRemoveLiquidity;
        bool beforeSwap; bool afterSwap; bool beforeDonate; bool afterDonate; bool beforeSwapReturnDelta; bool afterSwapReturnDelta;
        bool afterAddLiquidityReturnDelta; bool afterRemoveLiquidityReturnDelta;
    }

    uint24 public constant MAX_TOTAL_FEE_PIPS = 100_000;
    uint24 public constant MAX_EARLY_BUY_FEE_PIPS = 990_000;
    uint32 public constant MAX_EARLY_BUY_FEE_WINDOW = 1_800;
    uint256 public constant MODULE_GAS = 100_000;
    uint256 private constant PIPS = 1_000_000;
    address private constant HOLDERS = address(1);

    IPoolManager public immutable poolManager;
    address public immutable factory;
    uint16 public immutable lpLineHold;

    mapping(bytes32 => PoolConfig) private _pools;
    mapping(bytes32 => PoolKey) private _keys;
    mapping(bytes32 => Pending) private _pending;
    mapping(bytes32 => uint256) public tab;
    mapping(address => uint256) public creatorTabTotal;
    mapping(address => uint256) public protocolTab;
    address public protocolVault;

    event CreatorFeesClaimed(bytes32 indexed poolId, address indexed to, uint256 amount);
    event FeeAccrued(bytes32 indexed poolId, bool zeroForOne, int256 amountSpecified, uint256 fee, uint256 protocolPart);
    event FeeLocked(bytes32 indexed poolId);
    event FeesSwept(bytes32 indexed poolId, address indexed caller, uint256 creatorAmount, uint256 protocolAmount);
    event Graduated(bytes32 indexed poolId);
    event LpFeeActivated(bytes32 indexed poolId, uint24 lpFee);
    event PoolRegistered(bytes32 indexed poolId, address indexed recipient, Registration registration);
    event PoolSeeded(bytes32 indexed poolId, int24 tickLower, int24 tickUpper, uint128 liquidity, uint256 dustBurned);
    event ProtocolCollected(address indexed currency, address indexed vault, uint256 amount);
    event ProtocolFeeUpdated(bytes32 indexed poolId, uint24 oldFee, uint24 newFee);
    event ProtocolVaultUpdated(address indexed oldVault, address indexed newVault);
    event RecipientUpdated(bytes32 indexed poolId, address indexed oldRecipient, address indexed newRecipient);
    event SeedFeesHarvested(bytes32 indexed poolId, address indexed caller, uint256 quoteToCreator, uint256 tokensBurned);
    event TotalFeeUpdated(bytes32 indexed poolId, uint24 oldFee, uint24 newFee);

    error AlreadyRegistered();
    error AlreadySeeded();
    error AmountNotOwed(uint256 requested, uint256 owed);
    error DonationsLocked();
    error FeeIsLocked();
    error FeeOutOfBounds();
    error InexactDebit(uint256 debited, uint256 wanted);
    error InexactRedemption(uint256 expected);
    error InsufficientSeedSupply(uint256 required, uint256 held);
    error InvalidFeeConfig();
    error InvalidModule(address module);
    error InvalidPoolKey();
    error InvalidRecipient(address who);
    error InvalidStartTick(int24 startTick);
    error InvalidTickSpacing(int24 tickSpacing);
    error InvalidVault(address vault);
    error LiquidityRefused();
    error LiquiditySealed();
    error NativeTransferFailed();
    error NotFactory();
    error NotPoolManager();
    error NotRecipient();
    error OwnershipCannotBeRenounced();
    error PartialFillRejected();
    error PastOpening();
    error PoolNotAtStartTick();
    error PoolNotSeeded();
    error SeedLiquidityAboveTickCap(uint128 liquidity, uint128 cap);
    error SeedLiquidityZero();
    error SeedNotSingleSided();
    error SelfPayment();
    error UnknownPool();
    error ZeroAddress();
    error HookAddressNotValid(address hooks);

    modifier onlyPm() { if (msg.sender != address(poolManager)) revert NotPoolManager(); _; }
    modifier onlyFactory() { if (msg.sender != factory) revert NotFactory(); _; }

    constructor(address pm, address factory_, address vault, address owner_, uint16 hold) Ownable(owner_) {
        if (uint160(address(this)) & 0x3FFF != 0x38EC) revert HookAddressNotValid(address(this));
        if (factory_ == address(0)) revert ZeroAddress();
        if (vault == address(this) || vault.code.length == 0) revert InvalidVault(vault);
        poolManager = IPoolManager(pm);
        factory = factory_;
        lpLineHold = hold;
        protocolVault = vault;
        emit ProtocolVaultUpdated(address(0), vault);
    }

    receive() external payable {}

    function getHookPermissions() external pure returns (Permissions memory p) {
        p.beforeInitialize = true; p.afterInitialize = true; p.beforeAddLiquidity = true; p.beforeSwap = true; p.afterSwap = true;
        p.beforeDonate = true; p.beforeSwapReturnDelta = true; p.afterSwapReturnDelta = true;
    }

    // ---- launch ----

    function register(PoolKey calldata key, Registration calldata r) external onlyFactory {
        bytes32 id = V4.id(key);
        if (key.hooks != address(this) || key.fee != V4.DYNAMIC_FEE || (r.quote != key.currency0 && r.quote != key.currency1)) revert InvalidPoolKey();
        if (r.recipient == address(0)) revert ZeroAddress();
        PoolConfig storage c = _pools[id];
        if (c.exists) revert AlreadyRegistered();
        if (uint256(r.protocolFeePips) + r.lpFeePips > r.totalFeeMinPips || r.totalFeeMinPips > r.totalFeePips || r.totalFeePips > MAX_TOTAL_FEE_PIPS || r.lpLineTicks < r.graduationTicks) revert InvalidFeeConfig();
        if (r.earlyBuyFeeStartPips != 0 || r.earlyBuyFeeWindow != 0) {
            if (r.earlyBuyFeeStartPips <= r.totalFeePips || r.earlyBuyFeeStartPips > MAX_EARLY_BUY_FEE_PIPS || r.earlyBuyFeeWindow == 0 || r.earlyBuyFeeWindow > MAX_EARLY_BUY_FEE_WINDOW) revert InvalidFeeConfig();
        }
        if (r.liquidityPolicy != address(0) && r.liquidityPolicy.code.length == 0) revert InvalidModule(r.liquidityPolicy);
        c.totalFeePips = r.totalFeePips; c.lpFeePips = r.lpFeePips; c.protocolFeePips = r.protocolFeePips;
        c.exists = true; c.quoteIsCurrency0 = r.quote == key.currency0; c.liquiditySealed = r.liquiditySealed; c.feeLocked = r.feeLocked;
        c.graduationTick = int24(r.graduationTicks); c.lpLineTick = int24(r.lpLineTicks);
        if (r.graduationTicks == 0) c.stage = r.lpLineTicks == 0 ? Stage.LpActive : Stage.Graduated;
        c.totalFeeMinPips = r.totalFeeMinPips; c.totalFeeMaxPips = r.totalFeePips; c.liquidityPolicy = r.liquidityPolicy; c.recipient = r.recipient;
        if (r.earlyBuyFeeWindow != 0) {
            c.earlyBuyFeeUntil = uint40(block.timestamp + r.earlyBuyFeeWindow);
            c.earlyBuyFeeStartPips = r.earlyBuyFeeStartPips;
            c.earlyBuyFeeWindow = r.earlyBuyFeeWindow;
        }
        _keys[id] = key;
        _tset(_tReg(id));
        emit PoolRegistered(id, r.recipient, r);
    }

    function seed(bytes32 poolId, int24 startTick, uint256 supply) external onlyFactory {
        PoolConfig storage c = _pools[poolId];
        if (!c.exists) revert UnknownPool();
        if (c.seeded) revert AlreadySeeded();
        PoolKey memory k = _keys[poolId];
        {
            if (_price(poolId) != V4.sqrtPriceAtTick(startTick)) revert PoolNotAtStartTick();
        }
        if (startTick % k.tickSpacing != 0) revert InvalidStartTick(startTick);
        address token = c.quoteIsCurrency0 ? k.currency1 : k.currency0;
        {
            uint256 held = IERC20(token).balanceOf(address(this));
            if (held < supply) revert InsufficientSeedSupply(supply, held);
        }
        _place(c, k.tickSpacing, startTick, supply);
        if (c.stage == Stage.LpActive) poolManager.updateDynamicLPFee(k, c.lpFeePips);
        uint256 dust = supply - abi.decode(poolManager.unlock(abi.encode(uint8(0), abi.encode(poolId))), (uint256));
        if (dust != 0) IBurn(token).burn(dust);
        emit PoolSeeded(poolId, c.seedTickLower, c.seedTickUpper, c.seedLiquidity, dust);
    }

    /// a line registered at zero is no line: the pool is past it from birth
    function _lines(PoolConfig storage c, int24 start, int24 dir) private {
        int24 g = c.graduationTick;
        int24 l = c.lpLineTick;
        if (g != 0) c.graduationTick = start + dir * g;
        if (l != 0) c.lpLineTick = start + dir * l;
    }

    function _place(PoolConfig storage c, int24 ts, int24 startTick, uint256 supply) private {
        int24 edge = (887_272 / ts) * ts;
        uint160 start = V4.sqrtPriceAtTick(startTick);
        uint256 l;
        if (c.quoteIsCurrency0) {
            (c.seedTickLower, c.seedTickUpper) = (-edge, startTick);
            l = supply.mulDiv(1 << 96, start - V4.sqrtPriceAtTick(-edge));
            _lines(c, startTick, -1);
        } else {
            (c.seedTickLower, c.seedTickUpper) = (startTick, edge);
            uint160 top = V4.sqrtPriceAtTick(edge);
            l = supply.mulDiv(uint256(start).mulDiv(top, 1 << 96), top - start);
            _lines(c, startTick, 1);
        }
        if (l == 0) revert SeedLiquidityZero();
        uint256 cap = type(uint128).max / uint256(int256(887_272 / ts + (887_272 + ts - 1) / ts + 1));
        if (l > cap) revert SeedLiquidityAboveTickCap(uint128(l), uint128(cap));
        c.seeded = true;
        c.seedLiquidity = uint128(l);
    }

    // ---- PoolManager callbacks ----

    function beforeInitialize(address sender, PoolKey calldata key, uint160) external view onlyPm returns (bytes4) {
        if (sender != factory) revert NotFactory();
        if (!_pools[V4.id(key)].exists) revert UnknownPool();
        return this.beforeInitialize.selector;
    }

    function afterInitialize(address, PoolKey calldata, uint160, int24) external view onlyPm returns (bytes4) { return this.afterInitialize.selector; }

    function beforeAddLiquidity(address sender, PoolKey calldata key, ModifyLiquidityParams calldata params, bytes calldata hookData) external view onlyPm returns (bytes4) {
        PoolConfig storage c = _pools[V4.id(key)];
        if (!c.seeded) revert PoolNotSeeded();
        if (params.liquidityDelta > 0) {
            if (c.liquiditySealed) revert LiquiditySealed();
            address m = c.liquidityPolicy;
            if (m != address(0)) {
                (bool ok, bytes memory r) = m.staticcall{gas: MODULE_GAS}(abi.encodeCall(ILiquidityPolicy.allowed, (sender, key, params, hookData)));
                if (!ok || r.length != 32 || abi.decode(r, (uint256)) != 1) revert LiquidityRefused();
            }
        }
        return this.beforeAddLiquidity.selector;
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) { revert DonationsLocked(); }

    function beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata) external onlyPm returns (bytes4, int256, uint24) {
        bytes32 id = V4.id(key);
        PoolConfig storage c = _pools[id];
        _confirm(id, c, key);
        uint256 fee;
        if (_quoteNamed(c.quoteIsCurrency0, params)) fee = _before(sender, id, c, key, params);
        return (this.beforeSwap.selector, int256(fee << 128), 0);
    }

    /// the quote is the amount named when the trade spends it exactly, or asks for it exactly
    function _before(address sender, bytes32 id, PoolConfig storage c, PoolKey calldata key, SwapParams calldata params) private returns (uint256 fee) {
        bool exactIn = params.amountSpecified < 0;
        uint256 a = exactIn ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);
        uint256 rate = _rate(sender, id, c, exactIn);
        fee = _fee(a, rate, exactIn);
        _accrue(id, c, key, params, fee, _fee2(a, c.protocolFeePips, rate, exactIn));
    }

    function _fee(uint256 a, uint256 rate, bool gross) private pure returns (uint256) { return a.mulDiv(rate, gross ? PIPS : PIPS - rate); }

    function afterSwap(address sender, PoolKey calldata key, SwapParams calldata params, int256 delta, bytes calldata) external onlyPm returns (bytes4, int128) {
        return (this.afterSwap.selector, int128(int256(_after(sender, V4.id(key), key, params, delta))));
    }

    function _after(address sender, bytes32 id, PoolKey calldata key, SwapParams calldata params, int256 delta) private returns (uint256 fee) {
        PoolConfig storage c = _pools[id];
        uint256 rate = _rate(sender, id, c, params.zeroForOne == c.quoteIsCurrency0);
        bool named = _quoteNamed(c.quoteIsCurrency0, params);
        _full(params, delta, rate, named);
        if (!named) {
            int128 q = c.quoteIsCurrency0 ? V4.amount0(delta) : V4.amount1(delta);
            uint256 leg = q < 0 ? uint128(-q) : uint128(q);
            fee = _fee(leg, rate, q >= 0);
            _accrue(id, c, key, params, fee, _fee2(leg, c.protocolFeePips, rate, q >= 0));
        }
        _mark(id, c, c.quoteIsCurrency0, params.zeroForOne == c.quoteIsCurrency0);
    }

    function _fee2(uint256 a, uint256 pips, uint256 rate, bool gross) private pure returns (uint256) { return a.mulDiv(pips, gross ? PIPS : PIPS - rate); }

    function _full(SwapParams calldata params, int256 delta, uint256 rate, bool named) private pure {
        int256 want = params.amountSpecified;
        if (named) want += int256(_fee(want < 0 ? uint256(-want) : uint256(want), rate, want < 0));
        if (((params.amountSpecified < 0) == params.zeroForOne ? V4.amount0(delta) : V4.amount1(delta)) != want) revert PartialFillRejected();
    }

    function _quoteNamed(bool q0, SwapParams calldata p) private pure returns (bool) { return ((p.amountSpecified < 0) == p.zeroForOne) == q0; }

    function _accrue(bytes32 id, PoolConfig storage c, PoolKey calldata key, SwapParams calldata p, uint256 fee, uint256 part) private {
        if (part > fee) part = fee;
        emit FeeAccrued(id, p.zeroForOne, p.amountSpecified, fee, part);
        if (fee == 0) return;
        Pending storage x = _pending[id];
        x.creator += uint128(fee - part);
        x.protocol += uint128(part);
        poolManager.mint(address(this), uint160(c.quoteIsCurrency0 ? key.currency0 : key.currency1), fee);
    }

    function _rate(address sender, bytes32 id, PoolConfig storage c, bool buy) private view returns (uint256 r) {
        r = buy && !(sender == factory && _tget(_tReg(id))) ? _buyRate(c) : c.totalFeePips;
        if (c.stage == Stage.LpActive) r -= c.lpFeePips;
    }

    function _buyRate(PoolConfig storage c) private view returns (uint256) {
        uint256 t = c.totalFeePips;
        uint256 until = c.earlyBuyFeeUntil;
        if (block.timestamp >= until) return t;
        uint256 w = c.earlyBuyFeeWindow;
        uint256 s = c.earlyBuyFeeStartPips;
        uint256 left = until - block.timestamp;
        if (left > w) left = w;
        return t + Math.mulDiv(s - t, left, w, Math.Rounding.Ceil);
    }

    // ---- lines ----

    function _past(bool q0, uint160 price, int24 line) private pure returns (bool) { uint160 p = V4.sqrtPriceAtTick(line); return q0 ? price <= p : price >= p; }

    function _confirm(bytes32 id, PoolConfig storage c, PoolKey calldata key) private {
        Stage s = c.stage;
        if ((s != Stage.Crossed && s != Stage.LpCrossed) || _tget(_tCross(id))) return;
        if (s == Stage.Crossed) {
            c.stage = Stage.Graduated;
            emit Graduated(id);
            uint160 price = _price(id);
            if (_past(c.quoteIsCurrency0, price, c.lpLineTick)) { c.stage = Stage.LpCrossed; c.lpCrossedAt = uint32(block.timestamp); }
        } else {
            if (uint256(c.lpHeldSeconds) + (block.timestamp - c.lpCrossedAt) >= lpLineHold) {
                c.stage = Stage.LpActive;
                uint24 f = c.lpFeePips;
                poolManager.updateDynamicLPFee(key, f);
                emit LpFeeActivated(id, f);
            }
        }
    }

    function _mark(bytes32 id, PoolConfig storage c, bool q0, bool buy) private {
        uint160 price = _price(id);
        Stage s = c.stage;
        if (buy) {
            if (s == Stage.Below) {
                if (_past(q0, price, c.graduationTick)) { c.stage = Stage.Crossed; _tset(_tCross(id)); }
            } else if (s == Stage.Graduated) {
                if (_past(q0, price, c.lpLineTick)) { c.stage = Stage.LpCrossed; c.lpCrossedAt = uint32(block.timestamp); _tset(_tCross(id)); }
            }
            return;
        }
        if (q0 ? price > V4.sqrtPriceAtTick(c.seedTickUpper) : price < V4.sqrtPriceAtTick(c.seedTickLower)) revert PastOpening();
        if (s == Stage.Crossed) {
            if (!_past(q0, price, c.graduationTick)) c.stage = Stage.Below;
        } else if (s == Stage.LpCrossed && !_past(q0, price, c.lpLineTick)) {
            uint256 h = uint256(c.lpHeldSeconds) + (block.timestamp - c.lpCrossedAt);
            c.lpHeldSeconds = uint16(h > lpLineHold ? lpLineHold : h);
            c.stage = Stage.Graduated;
        }
    }

    function _price(bytes32 id) private view returns (uint160) { return uint160(uint256(poolManager.extsload(keccak256(abi.encode(id, uint256(6)))))); }

    // ---- claims ----

    function sweep(bytes32 poolId) external nonReentrant returns (uint256 creatorAmount, uint256 protocolAmount) { _known(poolId); return _sweep(poolId); }
    function harvestSeed(bytes32 poolId) external nonReentrant returns (uint256 quoteToCreator, uint256 tokensBurned) { _known(poolId); return _harvest(poolId); }

    function claim(bytes32 poolId, address to) external nonReentrant returns (uint256 amount) {
        _known(poolId);
        if (msg.sender != _pools[poolId].recipient) revert NotRecipient();
        if (to == address(0)) revert ZeroAddress();
        if (to == HOLDERS) revert InvalidRecipient(to);
        _sweep(poolId);
        _harvest(poolId);
        amount = tab[poolId];
        if (amount == 0) return 0;
        _checkTo(to);
        _payTab(poolId, to, amount);
    }

    function claimTab(bytes32 poolId, address to, uint256 amount) external nonReentrant returns (uint256) {
        _known(poolId);
        if (msg.sender != _pools[poolId].recipient) revert NotRecipient();
        uint256 have = tab[poolId];
        if (amount == 0) amount = have;
        if (amount > have) revert AmountNotOwed(amount, have);
        if (to == address(0)) revert ZeroAddress();
        if (to == HOLDERS) revert InvalidRecipient(to);
        if (amount == 0) return 0;
        _checkTo(to);
        _payTab(poolId, to, amount);
        return amount;
    }

    function collectProtocol(address currency) external nonReentrant returns (uint256 amount) {
        amount = protocolTab[currency];
        if (amount == 0) return 0;
        protocolTab[currency] = 0;
        address v = protocolVault;
        _send(currency, v, amount);
        emit ProtocolCollected(currency, v, amount);
    }

    function _checkTo(address to) private view {
        if (to == address(0)) revert ZeroAddress();
        if (to == address(this)) revert SelfPayment();
    }

    function _payTab(bytes32 poolId, address to, uint256 amount) private {
        address q = _quote(poolId);
        tab[poolId] -= amount;
        creatorTabTotal[q] -= amount;
        _send(q, to, amount);
        emit CreatorFeesClaimed(poolId, to, amount);
    }

    function _sweep(bytes32 poolId) private returns (uint256 a, uint256 b) {
        Pending memory x = _pending[poolId];
        (a, b) = (x.creator, x.protocol);
        if (a + b == 0) return (0, 0);
        delete _pending[poolId];
        address q = _quote(poolId);
        uint256 had = _bal(q);
        poolManager.unlock(abi.encode(uint8(1), abi.encode(q, a + b)));
        uint256 got = _bal(q) - had;
        if (got != a + b) { b = got.mulDiv(b, a + b); a = got - b; }
        tab[poolId] += a;
        creatorTabTotal[q] += a;
        protocolTab[q] += b;
        emit FeesSwept(poolId, msg.sender, a, b);
    }

    function _harvest(bytes32 poolId) private returns (uint256 quoteOut, uint256 burned) {
        PoolConfig storage c = _pools[poolId];
        if (!c.seeded) return (0, 0);
        address q = _quote(poolId);
        uint256 had = _bal(q);
        (quoteOut, burned) = abi.decode(poolManager.unlock(abi.encode(uint8(2), abi.encode(poolId))), (uint256, uint256));
        quoteOut = _bal(q) - had;
        if (quoteOut != 0) { tab[poolId] += quoteOut; creatorTabTotal[q] += quoteOut; }
        PoolKey storage k = _keys[poolId];
        if (burned != 0) IBurn(c.quoteIsCurrency0 ? k.currency1 : k.currency0).burn(burned);
        if (quoteOut != 0 || burned != 0) emit SeedFeesHarvested(poolId, msg.sender, quoteOut, burned);
    }

    function unlockCallback(bytes calldata data) external onlyPm returns (bytes memory) {
        (uint8 kind, bytes memory d) = abi.decode(data, (uint8, bytes));
        if (kind == 1) {
            (address q, uint256 amount) = abi.decode(d, (address, uint256));
            poolManager.burn(address(this), uint160(q), amount);
            poolManager.take(q, address(this), amount);
            return "";
        }
        bytes32 id = abi.decode(d, (bytes32));
        PoolConfig storage c = _pools[id];
        PoolKey memory k = _keys[id];
        bool q0 = c.quoteIsCurrency0;
        if (kind == 0) {
            (int256 delta,) = poolManager.modifyLiquidity(k, ModifyLiquidityParams(c.seedTickLower, c.seedTickUpper, int256(uint256(c.seedLiquidity)), 0), "");
            (int128 q, int128 t) = q0 ? (V4.amount0(delta), V4.amount1(delta)) : (V4.amount1(delta), V4.amount0(delta));
            if (q != 0 || t > 0) revert SeedNotSingleSided();
            uint256 owe = uint128(-t);
            address token = q0 ? k.currency1 : k.currency0;
            poolManager.sync(token);
            IERC20(token).safeTransfer(address(poolManager), owe);
            poolManager.settle();
            return abi.encode(owe);
        }
        (int256 got,) = poolManager.modifyLiquidity(k, ModifyLiquidityParams(c.seedTickLower, c.seedTickUpper, 0, 0), "");
        uint256 a0 = uint128(V4.amount0(got)); uint256 a1 = uint128(V4.amount1(got));
        if (a0 != 0) poolManager.take(k.currency0, address(this), a0);
        if (a1 != 0) poolManager.take(k.currency1, address(this), a1);
        return q0 ? abi.encode(a0, a1) : abi.encode(a1, a0);
    }

    function _send(address currency, address to, uint256 amount) private {
        if (currency == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert NativeTransferFailed();
            return;
        }
        uint256 had = IERC20(currency).balanceOf(address(this));
        IERC20(currency).safeTransfer(to, amount);
        uint256 spent = had - IERC20(currency).balanceOf(address(this));
        if (spent != amount) revert InexactDebit(spent, amount);
    }

    function _bal(address c) private view returns (uint256) { return c == address(0) ? address(this).balance : IERC20(c).balanceOf(address(this)); }

    // ---- levers ----

    function updateRecipient(bytes32 poolId, address newRecipient) external {
        _known(poolId);
        PoolConfig storage c = _pools[poolId];
        if (msg.sender != c.recipient) revert NotRecipient();
        if (newRecipient == address(0)) revert ZeroAddress();
        PoolKey storage k = _keys[poolId];
        (address q, address t) = c.quoteIsCurrency0 ? (k.currency0, k.currency1) : (k.currency1, k.currency0);
        if (newRecipient == HOLDERS) newRecipient = t;
        if (newRecipient == address(this) || newRecipient == factory || newRecipient == address(poolManager) || newRecipient == protocolVault || newRecipient == q || (newRecipient != t && newRecipient.codehash == t.codehash)) revert InvalidRecipient(newRecipient);
        emit RecipientUpdated(poolId, c.recipient, newRecipient);
        c.recipient = newRecipient;
        if (newRecipient == t && !c.feeLocked) { c.feeLocked = true; emit FeeLocked(poolId); }
    }

    function lowerTotalFee(bytes32 poolId, uint24 totalFee) external {
        _known(poolId);
        PoolConfig storage c = _pools[poolId];
        if (msg.sender != c.recipient) revert NotRecipient();
        if (c.feeLocked) revert FeeIsLocked();
        if (totalFee >= c.totalFeePips || totalFee < c.totalFeeMinPips) revert FeeOutOfBounds();
        emit TotalFeeUpdated(poolId, c.totalFeePips, totalFee);
        c.totalFeePips = totalFee;
    }

    function lockFee(bytes32 poolId) external {
        _known(poolId);
        PoolConfig storage c = _pools[poolId];
        if (msg.sender != c.recipient) revert NotRecipient();
        if (c.feeLocked) revert FeeIsLocked();
        c.feeLocked = true;
        emit FeeLocked(poolId);
    }

    function lowerProtocolFee(bytes32 poolId, uint24 protocolFee) external onlyOwner {
        _known(poolId);
        PoolConfig storage c = _pools[poolId];
        if (protocolFee >= c.protocolFeePips) revert FeeOutOfBounds();
        emit ProtocolFeeUpdated(poolId, c.protocolFeePips, protocolFee);
        c.protocolFeePips = protocolFee;
    }

    function setProtocolVault(address newVault) external onlyOwner {
        if (newVault == address(this) || newVault.code.length == 0) revert InvalidVault(newVault);
        emit ProtocolVaultUpdated(protocolVault, newVault);
        protocolVault = newVault;
    }

    function renounceOwnership() public pure override { revert OwnershipCannotBeRenounced(); }

    // ---- views ----

    function poolConfig(bytes32 poolId) external view returns (PoolConfig memory) { return _pools[poolId]; }
    function poolKey(bytes32 poolId) external view returns (PoolKey memory) { return _keys[poolId]; }
    function recipientOf(bytes32 poolId) external view returns (address) { return _pools[poolId].recipient; }
    function quoteOf(bytes32 poolId) external view returns (address) { _known(poolId); return _quote(poolId); }
    function pendingCreator(bytes32 poolId) external view returns (uint256) { return _pending[poolId].creator; }
    function pendingProtocol(bytes32 poolId) external view returns (uint256) { return _pending[poolId].protocol; }
    function custodyOwed(address currency) external view returns (uint256) { return creatorTabTotal[currency] + protocolTab[currency]; }
    function currentFeeRate(bytes32 poolId, address) external view returns (uint256) { _known(poolId); return _pools[poolId].totalFeePips; }
    function currentBuyFeeRate(bytes32 poolId) external view returns (uint256) { _known(poolId); return _buyRate(_pools[poolId]); }

    function _known(bytes32 id) private view { if (!_pools[id].exists) revert UnknownPool(); }
    function _quote(bytes32 id) private view returns (address) { return _pools[id].quoteIsCurrency0 ? _keys[id].currency0 : _keys[id].currency1; }

    // ---- transient ----

    function _tReg(bytes32 id) private pure returns (bytes32) { return keccak256(abi.encode(id, "registered")); }
    function _tCross(bytes32 id) private pure returns (bytes32) { return keccak256(abi.encode(id, "crossed")); }
    function _tset(bytes32 s) private { assembly ("memory-safe") { tstore(s, 1) } }
    function _tget(bytes32 s) private view returns (bool v) { assembly ("memory-safe") { v := tload(s) } }
}
