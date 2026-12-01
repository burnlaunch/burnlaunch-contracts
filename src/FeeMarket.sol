// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface IFeeVault {
    struct Lane { address to; address want; bool converts; uint16 shareBps; uint16 floorBps; }
    function sellable(address currency) external view returns (uint256);
    function owed(address currency, uint256 lane) external view returns (uint256);
    function laneAt(uint256 lane) external view returns (Lane memory);
    function laneCount() external view returns (uint256);
    function lanes() external view returns (Lane[] memory);
    function directOf(uint256 lane) external view returns (address);
    function converter() external view returns (address);
    function sellToHub(address currency, uint256 amount, uint256 hubOwed, address recipient, bytes calldata data) external returns (uint256);
    function release(uint256 lane, address currency, uint256 amount, uint256 minWant, bytes calldata data) external returns (uint256);
    function payHub() external payable;
}

interface ITaker {
    function onTake(bytes32 id, address sold, uint256 amount, address paidIn, uint256 owe, bytes calldata data) external;
}

/// One standing sale per currency (hub: for HYPE) or per lane (for the lane's own asset), at a price that
/// starts above the reporters' reference and falls toward a floor.
contract FeeMarket is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    struct Params { uint32 halfLife; uint16 bumpBps; uint16 floorBps; uint32 maxAge; uint32 fallHalfLife; }

    struct Market {
        address sell;
        uint8 kind;
        uint8 lane;
        bool paused;
        bool halted;
        uint32 halfLife;
        uint16 bumpBps;
        uint16 floorBps;
        uint32 maxAge;
        uint32 fallHalfLife;
        uint40 startedAt;
        uint40 anchorAt;
        uint64 level;
        uint48 epoch;
        uint256 anchor;
        address want;
    }

    struct Drip { uint128 perDay; uint88 budget; uint40 at; }

    uint8 internal constant HUB = 1;
    uint8 internal constant LANE = 2;
    uint8 internal constant NONE = 0;
    uint8 internal constant APPROVED = 1;
    uint8 internal constant POSTED = 2;

    uint256 public constant PRICE_ONE = 1e36;
    uint64 public constant MAX_LEVEL = 2e18;
    uint256 public constant MAX_ANCHOR = 2 ** 200;
    uint256 public constant FALL_SPAN = 4;
    uint256 public constant FAULT_BAND = 4;
    uint32 public constant MIN_RISE_SPAN = 3600;
    uint256 public constant RISE_DOUBLINGS = 2;
    uint32 public constant MIN_HALF_LIFE = 60;
    uint32 public constant MAX_HALF_LIFE = 604800;
    uint16 public constant MIN_BUMP_BPS = 100;
    uint16 public constant MAX_BUMP_BPS = 5000;
    uint16 public constant MIN_FLOOR_BPS = 10;
    uint16 public constant MAX_FLOOR_BPS = 2000;
    uint32 public constant MIN_MAX_AGE = 60;
    uint32 public constant MAX_MAX_AGE = 86400;
    uint32 public constant MIN_FALL_HALF_LIFE = 1200;
    uint32 public constant MAX_FALL_HALF_LIFE = 604800;

    address public immutable vault;

    mapping(address => uint256) internal _reporter;
    mapping(bytes32 => Market) internal _markets;
    mapping(bytes32 => address) public takerOf;
    address public guardian;
    uint48 public epoch;
    mapping(bytes32 => Drip) internal _drips;

    bool transient _taking;
    bytes32 transient _tId;
    address transient _tTaker;
    address transient _tRecipient;
    uint256 transient _tOwe;
    uint256 transient _tCredit;

    event AnchorPosted(bytes32 indexed market, uint256 reading, uint256 anchor, bool halted, bool restarted);
    event AnchorReset(bytes32 indexed market, uint256 anchor);
    event DripSet(bytes32 indexed market, uint256 perDay);
    event GuardianSet(address indexed guardian);
    event MarketOpened(bytes32 indexed market, uint8 kind, uint256 lane, address sell, address want, uint256 anchor);
    event ParamsSet(bytes32 indexed market, Params params);
    event PausedSet(bytes32 indexed market, bool paused);
    event ReporterSet(address indexed reporter, bool approved, uint256 epoch);
    event Take(bytes32 indexed market, address indexed taker, address recipient, uint256 amount, uint256 price, uint256 owe, uint256 left, uint256 level);
    event TakerSet(bytes32 indexed market, address taker);

    error AnchorTooHigh(uint256 anchor);
    error Expired(uint256 deadline);
    error InvalidMarket();
    error InvalidParams();
    error InvalidRecipient();
    error LaneChanged(uint256 lane);
    error LengthMismatch();
    error MarketExists(bytes32 market);
    error MarketHalted(bytes32 market);
    error MarketPaused(bytes32 market);
    error NativeTransferFailed();
    error NoMarket(bytes32 market);
    error NothingToSell();
    error NotReporter();
    error NotTaker(address taker);
    error NotTaking();
    error NotVault();
    error OwnershipCannotBeRenounced();
    error StaleAnchor(uint256 postedAt);
    error TakerIsDestination(uint256 lane);
    error TooExpensive(uint256 price, uint256 maxPrice);
    error Unpaid(uint256 credit, uint256 owe);
    error ZeroAddress();
    error ZeroAnchor();
    error ZeroPrice();

    constructor(address vault_, address owner_, address reporter) Ownable(owner_) {
        if (vault_.code.length == 0) revert NotVault();
        vault = vault_;
        if (reporter != address(0)) {
            _reporter[reporter] = APPROVED;
            emit ReporterSet(reporter, true, 0);
        }
    }

    // ---------------------------------------------------------------- ids

    function hubMarket(address sell) public pure returns (bytes32) {
        return keccak256(abi.encode(HUB, uint256(0), sell, address(0)));
    }

    function laneMarket(uint256 lane, address sell, address want) public pure returns (bytes32) {
        return keccak256(abi.encode(LANE, lane, sell, want));
    }

    // ---------------------------------------------------------------- views

    function market(bytes32 id) external view returns (Market memory) {
        Market storage m = _markets[id];
        if (m.kind == NONE) revert NoMarket(id);
        return m;
    }

    function isReporter(address who) external view returns (bool) { return _reporter[who] != NONE; }

    function drip(bytes32 id) public view returns (uint256 perDay, uint256 left) {
        Drip memory d = _drips[id];
        perDay = d.perDay;
        left = perDay == 0 ? type(uint256).max : _dripLeft(d);
    }

    function available(bytes32 id) public view returns (uint256 amount) {
        Market storage m = _markets[id];
        if (m.kind == NONE) revert NoMarket(id);
        amount = _lot(m);
        Drip memory d = _drips[id];
        if (d.perDay != 0) {
            uint256 left = _dripLeft(d);
            if (left < amount) amount = left;
        }
    }

    function price(bytes32 id) public view returns (uint256 current, uint256 floor, bool fresh) {
        Market storage m = _markets[id];
        if (m.kind == NONE) revert NoMarket(id);
        floor = Math.mulDiv(m.anchor, _floorLevel(m.floorBps), 1e18);
        fresh = _fresh(m);
        current = Math.mulDiv(m.anchor, _levelNow(m), 1e18);
    }

    function anchorBounds(bytes32 id) public view returns (uint256 lowest, uint256 highest) {
        Market storage m = _markets[id];
        if (m.kind == NONE) revert NoMarket(id);
        return _bounds(m);
    }

    // ---------------------------------------------------------------- the owner

    function openHub(address sell, Params calldata p, uint256 anchor) external onlyOwner returns (bytes32 id) {
        if (sell == address(0)) revert InvalidMarket();
        id = hubMarket(sell);
        if (_markets[id].kind != NONE) revert MarketExists(id);
        _checkParams(p);
        _checkAnchor(anchor);
        _open(id, HUB, 0, sell, address(0), p, anchor);
    }

    function openLane(uint256 lane, address sell, address want, Params calldata p, uint256 anchor) external onlyOwner returns (bytes32 id) {
        if (lane > type(uint8).max || sell == want || lane >= IFeeVault(vault).laneCount()) revert InvalidMarket();
        id = laneMarket(lane, sell, want);
        if (_markets[id].kind != NONE) revert MarketExists(id);
        _checkParams(p);
        _checkAnchor(anchor);
        IFeeVault.Lane memory l = IFeeVault(vault).laneAt(lane);
        if (!l.converts || l.want != want) revert InvalidMarket();
        _open(id, LANE, uint8(lane), sell, want, p, anchor);
    }

    function _open(bytes32 id, uint8 kind, uint8 lane, address sell, address want, Params calldata p, uint256 anchor) private {
        Market storage m = _markets[id];
        m.sell = sell;
        m.kind = kind;
        m.lane = lane;
        _setParams(m, p);
        m.anchor = anchor;
        m.want = want;
        _restart(m);
        emit ParamsSet(id, p);
        emit MarketOpened(id, kind, lane, sell, want, anchor);
    }

    function setParams(bytes32 id, Params calldata p) external onlyOwner {
        Market storage m = _existing(id);
        _checkParams(p);
        m.level = uint64(_levelNow(m));
        m.startedAt = uint40(block.timestamp);
        uint256 age = block.timestamp - m.anchorAt;
        bool staleBefore = age > m.maxAge;
        _setParams(m, p);
        emit ParamsSet(id, p);
        if (staleBefore && age <= m.maxAge && m.epoch == epoch) m.halted = true;
    }

    function resetAnchor(bytes32 id, uint256 anchor) external onlyOwner {
        Market storage m = _existing(id);
        _checkAnchor(anchor);
        m.anchor = anchor;
        m.anchorAt = 0;
        m.halted = false;
        emit AnchorReset(id, anchor);
    }

    function setPaused(bytes32 id, bool paused) external {
        if (msg.sender != owner() && !(paused && msg.sender == guardian)) revert OwnableUnauthorizedAccount(msg.sender);
        Market storage m = _existing(id);
        if (m.paused == paused) return;
        if (paused) { m.level = uint64(_levelNow(m)); m.startedAt = uint40(block.timestamp); }
        m.paused = paused;
        if (!paused) _restart(m);
        emit PausedSet(id, paused);
    }

    function setTaker(bytes32 id, address taker) external onlyOwner {
        _existing(id);
        takerOf[id] = taker;
        emit TakerSet(id, taker);
    }

    function setDrip(bytes32 id, uint256 perDay) external onlyOwner {
        if (perDay > type(uint88).max) revert InvalidParams();
        _existing(id);
        _drips[id] = Drip(uint128(perDay), 0, uint40(block.timestamp));
        emit DripSet(id, perDay);
    }

    function setGuardian(address who) external onlyOwner {
        guardian = who;
        emit GuardianSet(who);
    }

    function setReporter(address who, bool approved) external {
        if (msg.sender != owner() && !(!approved && msg.sender == guardian)) revert OwnableUnauthorizedAccount(msg.sender);
        if (who == address(0)) revert ZeroAddress();
        uint256 s = _reporter[who];
        if (approved == (s != NONE)) return;
        if (approved) {
            _reporter[who] = APPROVED;
        } else {
            if (s == POSTED) ++epoch;
            delete _reporter[who];
        }
        emit ReporterSet(who, approved, epoch);
    }

    function renounceOwnership() public pure override {
        revert OwnershipCannotBeRenounced();
    }

    // ---------------------------------------------------------------- reporters

    function postAnchor(bytes32 id, uint256 reading) public returns (uint256 anchor, bool halted) {
        if (_reporter[msg.sender] == NONE) revert NotReporter();
        Market storage m = _existing(id);
        if (m.anchorAt == block.timestamp && m.epoch == epoch) return (m.anchor, m.halted);
        _reporter[msg.sender] = POSTED;
        bool wasHalted = m.halted;
        bool wasLive = _fresh(m);
        (uint256 lo, uint256 hi) = _bounds(m);
        anchor = m.anchor;
        halted = reading > hi || reading * FAULT_BAND < lo;
        anchor = reading > hi ? hi : reading < lo ? lo : reading;
        m.anchor = anchor;
        m.anchorAt = uint40(block.timestamp);
        m.epoch = epoch;
        m.halted = halted;
        bool restarted;
        if (!halted && !wasLive) { _restart(m); restarted = true; }
        emit AnchorPosted(id, reading, anchor, halted, restarted);
    }

    function postAnchors(bytes32[] calldata ids, uint256[] calldata readings) external {
        if (_reporter[msg.sender] == NONE) revert NotReporter();
        if (ids.length != readings.length) revert LengthMismatch();
        for (uint256 i; i < ids.length; ++i) postAnchor(ids[i], readings[i]);
    }

    // ---------------------------------------------------------------- takers

    function take(bytes32 id, uint256 maxAmount, uint256 maxPrice, address recipient, uint256 deadline, bytes calldata data)
        external payable nonReentrant returns (uint256 amount, uint256 owe)
    {
        if (block.timestamp > deadline) revert Expired(deadline);
        if (recipient == address(0) || recipient == address(this)) revert InvalidRecipient();
        Market storage m = _existing(id);
        _gate(id, m);
        uint256 p;
        (amount, p, owe) = _quote(id, m, maxAmount, maxPrice);
        _taking = true;
        _tId = id;
        _tTaker = msg.sender;
        _tRecipient = recipient;
        _tOwe = owe;
        _tCredit = msg.value;
        if (m.kind == HUB) IFeeVault(vault).sellToHub(m.sell, amount, owe, recipient, data);
        else IFeeVault(vault).release(m.lane, m.sell, amount, owe, data);
        _emitTake(id, recipient, amount, p, owe);
        _finish();
    }

    function _emitTake(bytes32 id, address recipient, uint256 amount, uint256 p, uint256 owe) private {
        emit Take(id, msg.sender, recipient, amount, p, owe, available(id), _markets[id].level);
    }

    function _gate(bytes32 id, Market storage m) private view {
        address only = takerOf[id];
        if (only != address(0) && msg.sender != only) revert NotTaker(only);
        if (m.paused) revert MarketPaused(id);
        if (m.halted) revert MarketHalted(id);
        if (!_fresh(m)) revert StaleAnchor(m.anchorAt);
        if (m.kind == LANE) {
            IFeeVault.Lane memory l = IFeeVault(vault).laneAt(m.lane);
            if (!l.converts || l.want != m.want) revert LaneChanged(m.lane);
            if (msg.sender == l.to) revert TakerIsDestination(m.lane);
        }
    }

    function _quote(bytes32 id, Market storage m, uint256 maxAmount, uint256 maxPrice) private returns (uint256 amount, uint256 p, uint256 owe) {
        (p,,) = price(id);
        if (p == 0) revert ZeroPrice();
        if (p > maxPrice) revert TooExpensive(p, maxPrice);
        uint256 lot = available(id);
        amount = lot;
        if (amount > maxAmount) amount = maxAmount;
        if (amount == 0) revert NothingToSell();
        owe = Math.mulDiv(amount, p, PRICE_ONE, Math.Rounding.Ceil);
        _book(id, m, amount, lot);
    }

    function _finish() private {
        uint256 refund = _tCredit;
        _taking = false;
        _tCredit = 0;
        if (refund != 0) {
            (bool ok,) = msg.sender.call{value: refund}("");
            if (!ok) revert NativeTransferFailed();
        }
    }

    /// The vault hands a lane's HYPE over during a sale.
    receive() external payable {
        if (msg.sender != vault || !_taking) revert NotVault();
    }

    function payNative() external payable {
        if (!_taking) revert NotTaking();
        _tCredit += msg.value;
    }

    /// The vault hands over a hub lot: the taker is called back, then the sale's price is paid to the vault.
    function onSellToHub(address currency, uint256 amount, uint256 hubOwed, address, bytes calldata data) external {
        if (msg.sender != vault || !_taking) revert NotVault();
        if (data.length != 0) ITaker(_tTaker).onTake(_tId, currency, amount, address(0), hubOwed, data);
        uint256 credit = _tCredit;
        if (credit < hubOwed) revert Unpaid(credit, hubOwed);
        _tCredit = credit - hubOwed;
        IFeeVault(vault).payHub{value: hubOwed}();
    }

    /// The vault releases a lane's revenue: it goes to the recipient, and the lane's asset is collected from the taker.
    function onRelease(uint256, address currency, uint256 amount, address want, address to, bytes calldata data) external {
        if (msg.sender != vault || !_taking) revert NotVault();
        address recipient = _tRecipient;
        if (currency == address(0)) {
            (bool ok,) = recipient.call{value: amount}("");
            if (!ok) revert NativeTransferFailed();
        } else {
            IERC20(currency).safeTransfer(recipient, amount);
        }
        uint256 owe = _tOwe;
        if (data.length != 0) ITaker(_tTaker).onTake(_tId, currency, amount, want, owe, data);
        if (want == address(0)) {
            uint256 credit = _tCredit;
            if (credit < owe) revert Unpaid(credit, owe);
            _tCredit = credit - owe;
            (bool ok,) = to.call{value: owe}("");
            if (!ok) revert NativeTransferFailed();
        } else {
            IERC20(want).safeTransferFrom(_tTaker, to, owe);
        }
    }

    // ---------------------------------------------------------------- internals

    function _existing(bytes32 id) private view returns (Market storage m) {
        m = _markets[id];
        if (m.kind == NONE) revert NoMarket(id);
    }

    function _checkParams(Params calldata p) private pure {
        if (p.halfLife < MIN_HALF_LIFE || p.halfLife > MAX_HALF_LIFE) revert InvalidParams();
        if (p.bumpBps < MIN_BUMP_BPS || p.bumpBps > MAX_BUMP_BPS) revert InvalidParams();
        if (p.floorBps < MIN_FLOOR_BPS || p.floorBps > MAX_FLOOR_BPS) revert InvalidParams();
        if (p.maxAge < MIN_MAX_AGE || p.maxAge > MAX_MAX_AGE) revert InvalidParams();
        if (p.fallHalfLife < MIN_FALL_HALF_LIFE || p.fallHalfLife > MAX_FALL_HALF_LIFE) revert InvalidParams();
        if (uint256(p.maxAge) * FALL_SPAN > p.fallHalfLife) revert InvalidParams();
    }

    function _checkAnchor(uint256 anchor) private pure {
        if (anchor == 0) revert ZeroAnchor();
        if (anchor > MAX_ANCHOR) revert AnchorTooHigh(anchor);
    }

    function _setParams(Market storage m, Params calldata p) private {
        m.halfLife = p.halfLife;
        m.bumpBps = p.bumpBps;
        m.floorBps = p.floorBps;
        m.maxAge = p.maxAge;
        m.fallHalfLife = p.fallHalfLife;
    }

    function _restart(Market storage m) private {
        m.level = uint64(1e18 + 1e18 * uint256(m.bumpBps) / 10_000);
        m.startedAt = uint40(block.timestamp);
    }

    function _fresh(Market storage m) private view returns (bool) {
        return !m.halted && m.epoch == epoch && block.timestamp - m.anchorAt <= m.maxAge;
    }

    function _floorLevel(uint16 floorBps) private pure returns (uint256) {
        return (10_000 - uint256(floorBps)) * 1e14;
    }

    function _levelNow(Market storage m) private view returns (uint256 lvl) {
        lvl = m.level;
        if (!m.paused) {
            uint256 dt = block.timestamp - m.startedAt;
            lvl = lvl * uint256(_wadExp(-int256(dt * 693147180559945309 / m.halfLife))) / 1e18;
        }
        uint256 f = _floorLevel(m.floorBps);
        if (lvl < f) lvl = f;
    }

    function _bounds(Market storage m) private view returns (uint256 lowest, uint256 highest) {
        uint256 dt = block.timestamp - m.anchorAt;
        uint256 a = m.anchor;
        uint256 df = dt < m.maxAge ? dt : m.maxAge;
        lowest = Math.mulDiv(a, uint256(_wadExp(-int256(df * 693147180559945309 / m.fallHalfLife))), 1e18);
        if (lowest == 0) lowest = 1;
        uint256 span = m.maxAge > MIN_RISE_SPAN ? m.maxAge : MIN_RISE_SPAN;
        uint256 dr = dt < span ? dt : span;
        highest = Math.mulDiv(a, 1e18, uint256(_wadExp(-int256(RISE_DOUBLINGS * dr * 693147180559945309 / span))));
        if (highest > MAX_ANCHOR) highest = MAX_ANCHOR;
    }

    function _lot(Market storage m) private view returns (uint256) {
        if (m.kind == HUB) return IFeeVault(vault).sellable(m.sell);
        return IFeeVault(vault).owed(m.sell, m.lane);
    }

    function _dripLeft(Drip memory d) private view returns (uint256 left) {
        left = uint256(d.budget) + (block.timestamp - d.at) * d.perDay / 1 days;
        if (left > d.perDay) left = d.perDay;
    }

    function _book(bytes32 id, Market storage m, uint256 amount, uint256 lot) private {
        uint256 lvl = _levelNow(m);
        lvl = lvl + Math.mulDiv(lvl, uint256(m.bumpBps) * amount, lot * 10_000);
        if (lvl > MAX_LEVEL) lvl = MAX_LEVEL;
        m.level = uint64(lvl);
        m.startedAt = uint40(block.timestamp);
        Drip storage d = _drips[id];
        if (d.perDay != 0) {
            uint256 left = _dripLeft(d);
            d.budget = uint88(left - amount);
            d.at = uint40(block.timestamp);
        }
    }

    function _ceilDiv(uint256 a, uint256 b) private pure returns (uint256) {
        return a == 0 ? 0 : (a - 1) / b + 1;
    }

    /// e^(x / 1e18) * 1e18, the rational approximation also used by solmate's wadExp.
    function _wadExp(int256 x) private pure returns (int256 r) {
        unchecked {
            if (x <= -41446531673892822313) return 0;
            require(x < 135305999368893231589, "EXP_OVERFLOW");
            x = (x << 78) / 5 ** 18;
            int256 k = ((x << 96) / 54916777467707473351141471128 + 2 ** 95) >> 96;
            x = x - k * 54916777467707473351141471128;
            int256 y = x + 1346386616545796478920950773328;
            y = ((y * x) >> 96) + 57155421227552351082224309758442;
            int256 p = y + x - 94201549194550492254356042504812;
            p = ((p * y) >> 96) + 28719021644029726153956944680412240;
            p = p * x + (4385272521454847904659076985693276 << 96);
            int256 q = x - 2855989394907223263936484059900;
            q = ((q * x) >> 96) + 50020603652535783019961831881945;
            q = ((q * x) >> 96) - 533845033583426703283633433725380;
            q = ((q * x) >> 96) + 3604857256930695427073651918091429;
            q = ((q * x) >> 96) - 14423608567350463180887372962807573;
            q = ((q * x) >> 96) + 26449188498355588339934803723976023;
            assembly { r := sdiv(p, q) }
            r = int256((uint256(r) * 3822833074963236453042738258902158003155416615667) >> uint256(195 - k));
        }
    }
}
