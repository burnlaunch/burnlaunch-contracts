// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

interface IConverter {
    function onSellToHub(address currency, uint256 amount, uint256 hubOwed, address recipient, bytes calldata data) external;
    function onRelease(uint256 lane, address currency, uint256 amount, address want, address to, bytes calldata data) external;
    function payNative() external payable;
}

/// Receives the protocol's share of every fee and divides it among lanes (treasury, buyback).
contract ProtocolFeeVault is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    struct Lane {
        address to;
        address want;
        bool converts;
        uint16 shareBps;
        uint16 floorBps;
    }

    uint256 public constant BPS = 10_000;
    uint256 public constant MAX_LANES = 16;

    Lane[] internal _lanes;
    mapping(address => mapping(uint256 => uint256)) public owed;
    mapping(address => uint256) public totalOwed;
    address public converter;
    mapping(uint256 => address) public directOf;

    bool transient inHubSale;
    uint256 transient hubPaid;

    event Allocated(address indexed currency, uint256 amount);
    event ConverterUpdated(address indexed oldConverter, address indexed newConverter);
    event Delivered(uint256 indexed lane, address indexed currency, uint256 amount);
    event DirectUpdated(uint256 indexed lane, address currency);
    event FloorRaised(uint256 indexed lane, uint16 floorBps);
    event HubSold(address indexed currency, uint256 amount, uint256 received, address indexed recipient, uint256[] sold, uint256[] credited);
    event LaneAdded(uint256 indexed lane, address indexed to, address want, bool converts);
    event LaneUpdated(uint256 indexed lane, address indexed to, address want, bool converts);
    event Released(uint256 indexed lane, address indexed currency, uint256 amount, uint256 delivered);
    event SharesUpdated(uint16[] shares);
    event Withdrawn(uint256 indexed lane, address indexed currency, address indexed to, uint256 amount);

    error AmountNotOwed(uint256 requested, uint256 owed);
    error InexactDebit(uint256 debited, uint256 wanted);
    error InvalidConverter();
    error InvalidCurrency();
    error InvalidLane();
    error InvalidShares();
    error LaneFrozen();
    error NativeTransferFailed();
    error NotConverter();
    error NothingOwed();
    error NotInHubSale();
    error NotLaneDestination();
    error OwnershipCannotBeRenounced();
    error SelfPayment();
    error ShortDelivery(uint256 delivered, uint256 minimum);
    error ZeroAddress();

    constructor(address owner_, address treasury) Ownable(owner_) {
        if (treasury == address(0)) revert ZeroAddress();
        if (treasury == address(this)) revert SelfPayment();
        _lanes.push(Lane(treasury, address(0), false, uint16(BPS), 0));
        emit LaneAdded(0, treasury, address(0), false);
    }

    receive() external payable {}

    // ---- views ----

    function laneCount() external view returns (uint256) { return _lanes.length; }

    function laneAt(uint256 lane) external view returns (Lane memory) {
        if (lane >= _lanes.length) revert InvalidLane();
        return _lanes[lane];
    }

    function lanes() external view returns (Lane[] memory) { return _lanes; }

    function unallocated(address currency) public view returns (uint256) {
        uint256 b = _bal(currency);
        uint256 t = totalOwed[currency];
        return b > t ? b - t : 0;
    }

    /// What the converting lanes hold of a currency and may sell for HYPE.
    function sellable(address currency) public view returns (uint256 amount) {
        if (currency == address(0)) return 0;
        uint256 n = _lanes.length;
        for (uint256 i; i < n; ++i) {
            if (_hubLane(i, currency)) amount += owed[currency][i];
        }
        uint256 b = _bal(currency);
        if (amount > b) amount = b;
    }

    // ---- open to anyone ----

    function allocate(address currency) external nonReentrant returns (uint256 amount) {
        amount = unallocated(currency);
        if (amount == 0) return 0;
        uint256 n = _lanes.length;
        uint256 last = n;
        for (uint256 i = n; i > 0; --i) {
            if (_lanes[i - 1].shareBps != 0) { last = i - 1; break; }
        }
        if (last == n) return 0;
        uint256 left = amount;
        for (uint256 i; i < last; ++i) {
            uint256 part = amount * _lanes[i].shareBps / BPS;
            if (part != 0) { owed[currency][i] += part; left -= part; }
        }
        owed[currency][last] += left;
        totalOwed[currency] += amount;
        emit Allocated(currency, amount);
    }

    /// Sends a converting lane's own asset to its destination.
    function deliver(uint256 lane) external nonReentrant returns (uint256 amount) {
        if (lane >= _lanes.length) revert InvalidLane();
        Lane memory l = _lanes[lane];
        if (!l.converts || l.to == address(0)) revert InvalidLane();
        amount = owed[l.want][lane];
        if (amount == 0) revert NothingOwed();
        owed[l.want][lane] = 0;
        totalOwed[l.want] -= amount;
        _send(l.want, l.to, amount);
        emit Delivered(lane, l.want, amount);
    }

    /// A withdrawing lane's destination takes what the lane is owed.
    function withdraw(uint256 lane, address currency, address to, uint256 amount) external nonReentrant returns (uint256) {
        if (lane >= _lanes.length) revert InvalidLane();
        Lane memory l = _lanes[lane];
        if (l.converts || l.to == address(0) || msg.sender != l.to) revert NotLaneDestination();
        if (to == address(0)) revert ZeroAddress();
        uint256 o = owed[currency][lane];
        if (o == 0) revert NothingOwed();
        if (amount == 0) amount = o;
        if (amount > o) revert AmountNotOwed(amount, o);
        owed[currency][lane] = o - amount;
        totalOwed[currency] -= amount;
        _send(currency, to, amount);
        emit Withdrawn(lane, currency, to, amount);
        return amount;
    }

    // ---- the converter ----

    function sellToHub(address currency, uint256 amount, uint256 hubOwed, address recipient, bytes calldata data)
        external nonReentrant returns (uint256 received)
    {
        if (msg.sender != converter) revert NotConverter();
        if (currency == address(0)) revert InvalidCurrency();
        if (recipient == address(0)) revert ZeroAddress();
        (uint256[] memory sold, uint256 first) = _split(currency, amount);
        _debit(currency, recipient, amount);
        inHubSale = true;
        hubPaid = 0;
        IConverter(converter).onSellToHub(currency, amount, hubOwed, recipient, data);
        inHubSale = false;
        received = hubPaid;
        hubPaid = 0;
        if (received == 0 || received < hubOwed) revert ShortDelivery(received, hubOwed);
        uint256[] memory credited = _credit(sold, first, amount, received);
        emit HubSold(currency, amount, received, recipient, sold, credited);
    }

    function _split(address currency, uint256 amount) private returns (uint256[] memory sold, uint256 first) {
        uint256 n = _lanes.length;
        sold = new uint256[](n);
        uint256 total;
        first = n;
        for (uint256 i; i < n; ++i) {
            if (_hubLane(i, currency)) { uint256 o = owed[currency][i]; if (o != 0) { total += o; if (first == n) first = i; } }
        }
        if (amount == 0 || amount > total) revert AmountNotOwed(amount, total);
        uint256 left = amount;
        for (uint256 i = first + 1; i < n; ++i) {
            if (!_hubLane(i, currency)) continue;
            uint256 x = amount * owed[currency][i] / total;
            sold[i] = x; left -= x;
        }
        sold[first] = left;
        for (uint256 i; i < n; ++i) if (sold[i] != 0) owed[currency][i] -= sold[i];
        totalOwed[currency] -= amount;
    }

    function _credit(uint256[] memory sold, uint256, uint256 amount, uint256 received) private returns (uint256[] memory credited) {
        uint256 n = sold.length;
        credited = new uint256[](n);
        uint256 last;
        for (uint256 i = 1; i < n; ++i) if (sold[i] > sold[last]) last = i;
        uint256 left = received;
        for (uint256 i; i < n; ++i) {
            if (i == last) continue;
            if (sold[i] == 0) continue;
            uint256 c = received * sold[i] / amount;
            credited[i] = c; left -= c;
            owed[address(0)][i] += c;
        }
        credited[last] = left;
        owed[address(0)][last] += left;
        totalOwed[address(0)] += received;
    }

    function payHub() external payable {
        if (!inHubSale || msg.sender != converter) revert NotInHubSale();
        hubPaid += msg.value;
    }

    function release(uint256 lane, address currency, uint256 amount, uint256 minWant, bytes calldata data)
        external nonReentrant returns (uint256 delivered)
    {
        if (msg.sender != converter) revert NotConverter();
        if (lane >= _lanes.length) revert InvalidLane();
        Lane memory l = _lanes[lane];
        if (!l.converts || l.to == address(0)) revert InvalidLane();
        if (currency == l.want) revert InvalidLane();
        uint256 o = owed[currency][lane];
        if (amount == 0 || amount > o) revert AmountNotOwed(amount, o);
        uint256 before = _balOf(l.want, l.to);
        owed[currency][lane] = o - amount;
        totalOwed[currency] -= amount;
        if (currency == address(0)) _send(address(0), converter, amount);
        else _debit(currency, converter, amount);
        IConverter(converter).onRelease(lane, currency, amount, l.want, l.to, data);
        delivered = _balOf(l.want, l.to) - before;
        if (delivered == 0 || delivered < minWant) revert ShortDelivery(delivered, minWant);
        emit Released(lane, currency, amount, delivered);
    }

    // ---- the owner ----

    function addLane(address to, address want, bool converts) external onlyOwner returns (uint256 lane) {
        if (_lanes.length == MAX_LANES) revert InvalidLane();
        if (to == address(this)) revert SelfPayment();
        lane = _lanes.length;
        _lanes.push(Lane(to, want, converts, 0, 0));
        emit LaneAdded(lane, to, want, converts);
    }

    function setLane(uint256 lane, address to, address want, bool converts) external onlyOwner {
        if (lane >= _lanes.length) revert InvalidLane();
        Lane storage l = _lanes[lane];
        if (l.floorBps != 0) revert LaneFrozen();
        if (to == address(this)) revert SelfPayment();
        l.to = to; l.want = want; l.converts = converts;
        emit LaneUpdated(lane, to, want, converts);
    }

    function setDirect(uint256 lane, address currency) external onlyOwner {
        if (lane >= _lanes.length) revert InvalidLane();
        Lane memory l = _lanes[lane];
        if (l.floorBps != 0) revert LaneFrozen();
        if (!l.converts || (currency != address(0) && currency == l.want)) revert InvalidLane();
        directOf[lane] = currency;
        emit DirectUpdated(lane, currency);
    }

    function raiseFloor(uint256 lane, uint16 floorBps) external onlyOwner {
        if (lane >= _lanes.length) revert InvalidLane();
        Lane storage l = _lanes[lane];
        if (!l.converts || l.to == address(0)) revert InvalidLane();
        if (floorBps <= l.floorBps || floorBps > l.shareBps) revert InvalidLane();
        l.floorBps = floorBps;
        emit FloorRaised(lane, floorBps);
    }

    function setShares(uint16[] calldata shares, address[] calldata settleFirst) external onlyOwner nonReentrant {
        uint256 n = _lanes.length;
        if (shares.length != n) revert InvalidShares();
        uint256 sum;
        for (uint256 i; i < n; ++i) {
            if (shares[i] < _lanes[i].floorBps) revert InvalidShares();
            sum += shares[i];
        }
        if (sum != BPS) revert InvalidShares();
        for (uint256 j; j < settleFirst.length; ++j) _allocateNoGuard(settleFirst[j]);
        for (uint256 i; i < n; ++i) _lanes[i].shareBps = shares[i];
        emit SharesUpdated(shares);
    }

    function setConverter(address newConverter) external onlyOwner {
        if (newConverter != address(0) && newConverter.code.length == 0) revert InvalidConverter();
        emit ConverterUpdated(converter, newConverter);
        converter = newConverter;
    }

    function renounceOwnership() public pure override {
        revert OwnershipCannotBeRenounced();
    }

    // ---- internals ----

    function _allocateNoGuard(address currency) private {
        uint256 amount = unallocated(currency);
        if (amount == 0) return;
        uint256 n = _lanes.length;
        uint256 last = n;
        for (uint256 i = n; i > 0; --i) if (_lanes[i - 1].shareBps != 0) { last = i - 1; break; }
        if (last == n) return;
        uint256 left = amount;
        for (uint256 i; i < last; ++i) {
            uint256 part = amount * _lanes[i].shareBps / BPS;
            if (part != 0) { owed[currency][i] += part; left -= part; }
        }
        owed[currency][last] += left;
        totalOwed[currency] += amount;
        emit Allocated(currency, amount);
    }

    function _hubLane(uint256 i, address currency) private view returns (bool) {
        Lane storage l = _lanes[i];
        return l.converts && l.want != currency && directOf[i] != currency;
    }

    function _bal(address currency) private view returns (uint256) {
        return currency == address(0) ? address(this).balance : IERC20(currency).balanceOf(address(this));
    }

    function _balOf(address currency, address who) private view returns (uint256) {
        return currency == address(0) ? who.balance : IERC20(currency).balanceOf(who);
    }

    function _debit(address currency, address to, uint256 amount) private {
        uint256 had = IERC20(currency).balanceOf(address(this));
        IERC20(currency).safeTransfer(to, amount);
        uint256 debited = had - IERC20(currency).balanceOf(address(this));
        if (debited != amount) revert InexactDebit(debited, amount);
    }

    function _send(address currency, address to, uint256 amount) private {
        if (currency == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert NativeTransferFailed();
        } else {
            IERC20(currency).safeTransfer(to, amount);
        }
    }
}
