// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {V4, IPoolManager, PoolKey, SwapParams} from "./V4.sol";

interface IQuotes { function isEnabled(address) external view returns (bool); }
struct Registration {
    address recipient; address quote; uint24 totalFeePips; uint24 totalFeeMinPips; uint24 protocolFeePips; uint24 lpFeePips; bool feeLocked;
    uint24 earlyBuyFeeStartPips; uint32 earlyBuyFeeWindow; address liquidityPolicy; bool liquiditySealed; uint24 graduationTicks; uint24 lpLineTicks;
}
interface IHook {
    function register(PoolKey calldata key, Registration calldata r) external;
    function seed(bytes32 poolId, int24 startTick, uint256 supply) external;
    function protocolVault() external view returns (address);
    function recipientOf(bytes32) external view returns (address);
    function poolKey(bytes32) external view returns (PoolKey memory);
    function quoteOf(bytes32) external view returns (address);
    function poolManager() external view returns (address);
    function factory() external view returns (address);
    function claim(bytes32 poolId, address to) external returns (uint256);
}
interface IToken {
    struct Socials { string telegram; string twitter; string discord; string website; string extra; }
    struct Profile { string logo; string description; Socials socials; }
    struct RewardTerms { uint32 streamDuration; uint16 pushBountyBps; uint128 pushFloor; }
    function initialize(string calldata, string calldata, string calldata, address, uint256, address, Profile calldata) external;
    function initializePool(bytes32, RewardTerms calldata) external;
    function hook() external view returns (address);
    function factory() external view returns (address);
    function custodian() external view returns (address);
}
interface ISplitter {
    function initialize(address, bytes32, address, address, address[] calldata, uint16[] calldata) external;
    function factory() external view returns (address);
    function isMaster() external view returns (bool);
}

contract LaunchFactory is Ownable2StepUpgradeable, UUPSUpgradeable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    struct LaunchConfig {
        uint256 moduleSetId; address quote; uint256 baseSupply; int24 tickSpacing; int24 startTick; uint24 graduationTicks; uint24 lpLineTicks;
        uint24 totalFeePips; uint24 totalFeeMinPips; uint24 protocolFeePips; uint24 lpFeePips; uint24 earlyBuyFeeStartPips; uint32 earlyBuyFeeWindow;
        address liquidityPolicy; bool liquiditySealed; uint32 streamDuration; uint16 pushBountyBps; uint128 pushFloor; bool enabled; bool exists;
    }
    struct ModuleSet { address hook; address tokenMaster; address splitterMaster; bool exists; }
    struct Permit { uint256 deadline; uint8 v; bytes32 r; bytes32 s; }
    struct LaunchParams {
        string name; string symbol; string metadataURI; IToken.Profile profile; uint256 configId; uint256 supply; bytes32 salt;
        address[] feeRecipients; uint16[] feeShares; uint256 firstBuyAmount; uint256 firstBuyMinOut; Permit permit;
    }

    address public constant HOLDERS = address(1);
    uint160 private constant MIN_LIMIT = 4295128740;
    uint160 private constant MAX_LIMIT = 1461446703485210103287273052203988822378723970341;
    IPoolManager public immutable poolManager;

    address public quoteRegistry;
    address public launchFeeRecipient;
    uint256 public launchFee;
    bool public launchEnabled;
    uint256 public moduleSetCount;
    uint256 public configCount;
    mapping(uint256 => ModuleSet) private _modules;
    mapping(bytes32 codehash => bool) private _clones;
    mapping(uint256 => LaunchConfig) private _configs;

    event ConfigEnabled(uint256 indexed id, bool enabled);
    event ConfigPublished(uint256 indexed id, LaunchConfig config);
    event FeeSplitterDeployed(bytes32 indexed poolId, address indexed splitter, address[] recipients, uint16[] shares);
    event LaunchEnabled(bool enabled);
    event LaunchFeeRecipientUpdated(address indexed oldRecipient, address indexed newRecipient);
    event LaunchFeesCollected(address indexed recipient, uint256 amount);
    event LaunchFeeUpdated(uint256 oldFee, uint256 newFee);
    event ModuleSetPublished(uint256 indexed id, address indexed hook, address indexed tokenMaster, address splitterMaster);
    event QuoteRegistryUpdated(address indexed oldRegistry, address indexed newRegistry);
    event TokenLaunched(address indexed token, address indexed creator, bytes32 indexed poolId, uint256 configId, address quote, bool quoteIsCurrency0, uint256 supply, int24 startTick, address feeRecipient, bool feeLocked, uint256 firstBuyIn, uint256 firstBuyOut);

    error ConfigDisabled();
    error EmptyString();
    error FirstBuySlippage(uint256 received, uint256 minimum);
    error IncorrectValue();
    error InvalidConfig();
    error InvalidConfigId();
    error InvalidFeeRecipient();
    error InvalidFeeRoute();
    error InvalidStartTick(int24 startTick);
    error InvalidTickSpacing(int24 tickSpacing);
    error LaunchesPaused();
    error LaunchFeeTransferFailed();
    error ModuleMismatch();
    error NothingToCollect();
    error NotPoolManager();
    error NotRecipient();
    error OwnershipCannotBeRenounced();
    error PermitFailed();
    error QuoteNotEnabled(address quote);
    error SplitterNotSet();
    error SupplyNotWholeCoins(uint256 supply);
    error SupplyOutOfRange(uint256 supply);
    error UnknownModuleSet();
    error WrongPoolManager();
    error ZeroAddress();

    constructor(address pm) {
        poolManager = IPoolManager(pm);
        _disableInitializers();
    }

    function initialize(address owner_, address registry, address feeRecipient) external initializer {
        if (registry == address(0) || feeRecipient == address(0)) revert ZeroAddress();
        __Ownable_init(owner_);
        quoteRegistry = registry;
        launchFeeRecipient = feeRecipient;
    }

    // ---- launch ----

    struct Vars { address token; bytes32 poolId; bool q0; uint256 supply; int24 startTick; address recipient; bool locked; uint256 out; PoolKey key; LaunchConfig c; ModuleSet m; }

    function launch(LaunchParams calldata p) external payable nonReentrant returns (address token, bytes32 poolId) {
        if (!launchEnabled) revert LaunchesPaused();
        Vars memory v;
        v.c = _configs[p.configId];
        if (!v.c.exists) revert InvalidConfigId();
        if (!v.c.enabled) revert ConfigDisabled();
        if (bytes(p.name).length == 0 || bytes(p.symbol).length == 0) revert EmptyString();
        if (!IQuotes(quoteRegistry).isEnabled(v.c.quote)) revert QuoteNotEnabled(v.c.quote);
        v.supply = p.supply == 0 ? v.c.baseSupply : p.supply;
        if (v.supply < 1e27 || v.supply > 1e33) revert SupplyOutOfRange(v.supply);
        if (v.supply % 1 ether != 0) revert SupplyNotWholeCoins(v.supply);
        if (msg.value != launchFee + (v.c.quote == address(0) ? p.firstBuyAmount : 0)) revert IncorrectValue();
        if (v.c.quote != address(0) && p.firstBuyAmount != 0) {
            _permit(v.c.quote, p);
            IERC20(v.c.quote).safeTransferFrom(msg.sender, address(this), p.firstBuyAmount);
        }
        _create(p, v);
        (v.recipient, v.locked) = _route(v.m, v.c.quote, v.token, v.poolId, p.feeRecipients, p.feeShares);
        _open(v);
        if (p.firstBuyAmount != 0) _firstBuy(p, v);
        _emit(p, v);
        return (v.token, v.poolId);
    }

    function _create(LaunchParams calldata p, Vars memory v) private {
        v.m = _modules[v.c.moduleSetId];
        int24 tick = v.c.startTick + _shift(v.supply, v.c.baseSupply, v.c.tickSpacing);
        v.token = Clones.cloneDeterministic(v.m.tokenMaster, keccak256(abi.encode(msg.sender, p.salt)));
        v.q0 = v.c.quote < v.token;
        v.startTick = v.q0 ? tick : -tick;
        v.key = PoolKey(v.q0 ? v.c.quote : v.token, v.q0 ? v.token : v.c.quote, V4.DYNAMIC_FEE, v.c.tickSpacing, v.m.hook);
        v.poolId = V4.id(v.key);
        IToken(v.token).initialize(p.name, p.symbol, p.metadataURI, msg.sender, v.supply, v.m.hook, p.profile);
    }

    function _open(Vars memory v) private {
        LaunchConfig memory c = v.c;
        Registration memory r;
        r.recipient = v.recipient; r.quote = c.quote; r.totalFeePips = c.totalFeePips; r.totalFeeMinPips = c.totalFeeMinPips;
        r.protocolFeePips = c.protocolFeePips; r.lpFeePips = c.lpFeePips; r.feeLocked = v.locked; r.earlyBuyFeeStartPips = c.earlyBuyFeeStartPips;
        r.earlyBuyFeeWindow = c.earlyBuyFeeWindow; r.liquidityPolicy = c.liquidityPolicy; r.liquiditySealed = c.liquiditySealed;
        r.graduationTicks = c.graduationTicks; r.lpLineTicks = c.lpLineTicks;
        IHook(v.m.hook).register(v.key, r);
        poolManager.initialize(v.key, V4.sqrtPriceAtTick(v.startTick));
        IHook(v.m.hook).seed(v.poolId, v.startTick, v.supply);
        IToken(v.token).initializePool(v.poolId, IToken.RewardTerms(c.streamDuration, c.pushBountyBps, c.pushFloor));
    }

    function _firstBuy(LaunchParams calldata p, Vars memory v) private {
        v.out = abi.decode(poolManager.unlock(abi.encode(v.key, v.q0, p.firstBuyAmount, msg.sender)), (uint256));
        if (v.out < p.firstBuyMinOut) revert FirstBuySlippage(v.out, p.firstBuyMinOut);
    }

    function _emit(LaunchParams calldata p, Vars memory v) private {
        emit TokenLaunched(v.token, msg.sender, v.poolId, p.configId, v.c.quote, v.q0, v.supply, v.startTick, v.recipient, v.locked, p.firstBuyAmount, v.out);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (PoolKey memory key, bool q0, uint256 amount, address buyer) = abi.decode(data, (PoolKey, bool, uint256, address));
        int256 d = poolManager.swap(key, SwapParams(q0, -int256(amount), q0 ? MIN_LIMIT : MAX_LIMIT), "");
        (int128 a, int128 b) = q0 ? (V4.amount0(d), V4.amount1(d)) : (V4.amount1(d), V4.amount0(d));
        (address quote, address token) = q0 ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        uint256 owe = uint128(-a);
        poolManager.sync(quote);
        if (quote == address(0)) poolManager.settle{value: owe}();
        else { IERC20(quote).safeTransfer(address(poolManager), owe); poolManager.settle(); }
        uint256 out = uint128(b);
        if (out != 0) poolManager.take(token, buyer, out);
        return abi.encode(out);
    }

    function _permit(address quote, LaunchParams calldata p) private {
        if (p.permit.deadline == 0) return;
        try IERC20Permit(quote).permit(msg.sender, address(this), p.firstBuyAmount, p.permit.deadline, p.permit.v, p.permit.r, p.permit.s) {} catch {
            if (IERC20(quote).allowance(msg.sender, address(this)) < p.firstBuyAmount) revert PermitFailed();
        }
    }

    function _route(ModuleSet memory m, address quote, address token, bytes32 poolId, address[] calldata r, uint16[] calldata s) private returns (address, bool) {
        uint256 n = r.length;
        if (n != s.length) revert InvalidFeeRoute();
        address vault = IHook(m.hook).protocolVault();
        if (n == 0) { _payable(msg.sender, m.hook, quote, token, vault); return (msg.sender, false); }
        if (n == 1) {
            address a = r[0] == HOLDERS ? token : r[0];
            _payable(a, m.hook, quote, token, vault);
            if (a == address(0) || s[0] != 10_000) revert InvalidFeeRoute();
            return (a, a == token);
        }
        return (_split(Sp(m.splitterMaster, m.hook, quote, token, poolId, vault, poolId), r, s), true);
    }

    struct Sp { address master; address hook; address quote; address token; bytes32 poolId; address vault; bytes32 salt; }

    function _split(Sp memory x, address[] calldata r, uint16[] calldata s) private returns (address splitter) {
        if (x.master == address(0)) revert SplitterNotSet();
        address[] memory to = new address[](r.length);
        for (uint256 i; i < r.length; ++i) {
            to[i] = r[i] == HOLDERS ? x.token : r[i];
            _payable(to[i], x.hook, x.quote, x.token, x.vault);
        }
        splitter = Clones.cloneDeterministic(x.master, x.salt);
        ISplitter(splitter).initialize(x.hook, x.poolId, x.quote, x.token, to, s);
        emit FeeSplitterDeployed(x.poolId, splitter, to, s);
    }

    function _payable(address a, address hook_, address quote, address token, address vault) private view {
        if (a == hook_ || a == address(this) || a == address(poolManager) || a == vault || a == quoteRegistry || a == quote) revert InvalidFeeRecipient();
        if (a != token && _isClone(a)) revert InvalidFeeRecipient();
    }

    function _isClone(address a) private view returns (bool) {
        bytes32 h = a.codehash;
        for (uint256 i; i < moduleSetCount; ++i) if (h == _cloneHash(_modules[i].tokenMaster) || h == _cloneHash(_modules[i].splitterMaster) || a == _modules[i].tokenMaster || a == _modules[i].splitterMaster) return true;
        return false;
    }

    error SeedLiquidityAboveTickCap(uint128 liquidity, uint128 cap);
    error SeedLiquidityZero();
    error SafeCastOverflow();

    /// the seed a supply would place at this tick, under the pool manager's own limits
    function _checkSeed(int24 tick, int24 ts, uint256 supply) private pure {
        int24 edge = (887_272 / ts) * ts;
        if (tick <= -edge || tick > edge) revert InvalidStartTick(tick);
        uint256 l = Math.mulDiv(supply, 1 << 96, V4.sqrtPriceAtTick(tick) - V4.sqrtPriceAtTick(-edge));
        if (l > type(uint128).max) revert SafeCastOverflow();
        if (l == 0) revert SeedLiquidityZero();
        uint256 cap = type(uint128).max / uint256(int256(int24(887_272) / ts + (int24(887_272) + ts - 1) / ts + 1));
        if (l > cap) revert SeedLiquidityAboveTickCap(uint128(l), uint128(cap));
    }

    /// ticks by which a different supply moves the opening price: log(supply / base) / log(1.0001), to the nearest spacing
    function _shift(uint256 supply, uint256 base, int24 spacing) private pure returns (int24) {
        if (supply == base) return 0;
        uint256 r = Math.mulDiv(supply, 1 << 192, base);
        int256 lo = -200_000; int256 hi = 200_000;
        while (lo < hi) { int256 m = (lo + hi + 1) >> 1; uint256 p = V4.sqrtPriceAtTick(int24(m)); if (p * p <= r) lo = m; else hi = m - 1; }
        int256 ts = spacing;
        int256 a = lo >= 0 ? (lo / ts) * ts : -((-lo + ts - 1) / ts) * ts;
        int256 b = a + ts;
        uint256 pa = V4.sqrtPriceAtTick(int24(a)); uint256 pb = V4.sqrtPriceAtTick(int24(b > 887_272 ? int256(887_272) : b));
        return int24(Math.mulDiv(pa, pb, 1) <= r ? b : a);
    }

    // ---- splitters after launch ----

    function deploySplitter(uint256 moduleSetId, bytes32 poolId, bytes32 salt, address[] calldata recipients, uint16[] calldata shares) external nonReentrant returns (address) {
        Sp memory x;
        {
            ModuleSet memory m = _modules[moduleSetId];
            if (!m.exists) revert UnknownModuleSet();
            (x.master, x.hook) = (m.splitterMaster, m.hook);
        }
        if (msg.sender != IHook(x.hook).recipientOf(poolId)) revert NotRecipient();
        if (recipients.length < 2 || recipients.length != shares.length) revert InvalidFeeRoute();
        PoolKey memory k = IHook(x.hook).poolKey(poolId);
        x.quote = IHook(x.hook).quoteOf(poolId);
        x.token = k.currency0 == x.quote ? k.currency1 : k.currency0;
        x.poolId = poolId;
        x.vault = IHook(x.hook).protocolVault();
        x.salt = keccak256(abi.encode(poolId, msg.sender, salt));
        return _split(x, recipients, shares);
    }

    function predictTokenAddress(address sender, bytes32 salt, uint256 configId) external view returns (address) {
        if (!_configs[configId].exists) revert InvalidConfigId();
        return Clones.predictDeterministicAddress(_modules[_configs[configId].moduleSetId].tokenMaster, keccak256(abi.encode(sender, salt)));
    }

    function predictSplitterAddress(uint256 configId, bytes32 poolId) external view returns (address) {
        if (!_configs[configId].exists) revert InvalidConfigId();
        return Clones.predictDeterministicAddress(_modules[_configs[configId].moduleSetId].splitterMaster, poolId);
    }

    // ---- owner ----

    function publishModuleSet(address hook_, address tokenMaster, address splitterMaster) external onlyOwner returns (uint256 id) {
        if (hook_ == address(0) || tokenMaster == address(0)) revert ZeroAddress();
        if (IHook(hook_).poolManager() != address(poolManager)) revert WrongPoolManager();
        if (IHook(hook_).factory() != address(this) || IToken(tokenMaster).factory() != address(this) || IToken(tokenMaster).hook() != hook_) revert ModuleMismatch();
        if (IToken(tokenMaster).custodian() != address(poolManager)) revert WrongPoolManager();
        if (splitterMaster != address(0) && (ISplitter(splitterMaster).factory() != address(this) || !ISplitter(splitterMaster).isMaster())) revert ModuleMismatch();
        id = moduleSetCount++;
        _modules[id] = ModuleSet(hook_, tokenMaster, splitterMaster, true);
        _clones[_cloneHash(tokenMaster)] = true;
        if (splitterMaster != address(0)) _clones[_cloneHash(splitterMaster)] = true;
        emit ModuleSetPublished(id, hook_, tokenMaster, splitterMaster);
    }

    function _cloneHash(address master) private pure returns (bytes32) { return keccak256(abi.encodePacked(hex"363d3d373d3d3d363d73", master, hex"5af43d82803e903d91602b57fd5bf3")); }

    function publishConfig(LaunchConfig memory c) external onlyOwner returns (uint256 id) {
        if (!_modules[c.moduleSetId].exists) revert UnknownModuleSet();
        if (!IQuotes(quoteRegistry).isEnabled(c.quote)) revert QuoteNotEnabled(c.quote);
        if (c.tickSpacing < 1 || c.tickSpacing > 32_767) revert InvalidTickSpacing(c.tickSpacing);
        if (c.startTick % c.tickSpacing != 0) revert InvalidStartTick(c.startTick);
        if (c.startTick <= -(887_272 / c.tickSpacing) * c.tickSpacing || c.startTick > (887_272 / c.tickSpacing) * c.tickSpacing) revert InvalidStartTick(c.startTick);
        if (c.protocolFeePips + c.lpFeePips > c.totalFeeMinPips || c.totalFeeMinPips > c.totalFeePips || c.totalFeePips > 100_000 || c.lpLineTicks < c.graduationTicks || c.lpLineTicks > 887_272) revert InvalidConfig();
        if (c.liquidityPolicy != address(0) && c.liquidityPolicy.code.length == 0) revert InvalidConfig();
        if (c.earlyBuyFeeStartPips != 0 || c.earlyBuyFeeWindow != 0) {
            if (c.earlyBuyFeeStartPips <= c.totalFeePips || c.earlyBuyFeeStartPips > 990_000 || c.earlyBuyFeeWindow == 0 || c.earlyBuyFeeWindow > 1_800) revert InvalidConfig();
        }
        if (c.baseSupply < 1e27 || c.baseSupply > 1e33 || c.baseSupply % 1 ether != 0) revert InvalidConfig();
        if (c.streamDuration < 600 || c.streamDuration > 2_592_000 || c.pushBountyBps > 500) revert InvalidConfig();
        _checkSeed(c.startTick, c.tickSpacing, c.baseSupply);
        _checkSeed(c.startTick + _shift(1e33, c.baseSupply, c.tickSpacing), c.tickSpacing, 1e33);
        if (int256(c.startTick) - int256(uint256(c.lpLineTicks)) <= -(887_272 / int256(c.tickSpacing)) * c.tickSpacing) revert InvalidConfig();
        c.exists = true;
        c.enabled = false;
        id = configCount++;
        _configs[id] = c;
        emit ConfigPublished(id, c);
    }

    function setConfigEnabled(uint256 id, bool enabled) external onlyOwner { if (!_configs[id].exists) revert InvalidConfigId(); if (enabled && !IQuotes(quoteRegistry).isEnabled(_configs[id].quote)) revert QuoteNotEnabled(_configs[id].quote); _configs[id].enabled = enabled; emit ConfigEnabled(id, enabled); }
    function setLaunchEnabled(bool enabled) external onlyOwner { launchEnabled = enabled; emit LaunchEnabled(enabled); }
    function setLaunchFee(uint256 newFee) external onlyOwner { emit LaunchFeeUpdated(launchFee, newFee); launchFee = newFee; }
    function setLaunchFeeRecipient(address recipient) external onlyOwner { if (recipient == address(0) || recipient == address(this)) revert ZeroAddress(); emit LaunchFeeRecipientUpdated(launchFeeRecipient, recipient); launchFeeRecipient = recipient; }
    function setQuoteRegistry(address registry) external onlyOwner { if (registry.code.length == 0) revert ZeroAddress(); emit QuoteRegistryUpdated(quoteRegistry, registry); quoteRegistry = registry; }

    function collectLaunchFees() external nonReentrant returns (uint256 amount) {
        amount = address(this).balance;
        if (amount == 0) revert NothingToCollect();
        (bool ok,) = launchFeeRecipient.call{value: amount}("");
        if (!ok) revert LaunchFeeTransferFailed();
        emit LaunchFeesCollected(launchFeeRecipient, amount);
    }

    function getConfig(uint256 id) external view returns (LaunchConfig memory cfg) { cfg = _configs[id]; if (!cfg.exists) revert InvalidConfigId(); }
    function getModuleSet(uint256 id) external view returns (ModuleSet memory mods) { mods = _modules[id]; if (!mods.exists) revert UnknownModuleSet(); }
    function renounceOwnership() public pure override { revert OwnershipCannotBeRenounced(); }
    function _authorizeUpgrade(address) internal override onlyOwner {}
}
