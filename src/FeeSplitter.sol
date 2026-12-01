// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

interface IFeeSource {
    function claim(bytes32 poolId, address to) external returns (uint256);
    function claimTab(bytes32 poolId, address to, uint256 amount) external returns (uint256);
    function protocolVault() external view returns (address);
}
interface ICustodian { function custodian() external view returns (address); }

contract FeeSplitter is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint256 public constant GENERATION = 1;
    uint256 public constant BPS = 10_000;
    uint256 public constant MAX_RECIPIENTS = 4;
    address public constant HOLDERS = address(1);
    address public immutable factory;

    bool public isMaster;
    address public feeSource;
    bytes32 public poolId;
    address public quote;
    address public token;
    address[] private _recipients;
    uint16[] private _shares;
    mapping(address => uint256) public owed;
    uint256 public totalOwed;

    event ClaimFailed(bytes reason);
    event Collected(address indexed recipient, address indexed to, uint256 amount);
    event Distributed(uint256 amount);
    event Rotated(uint256 indexed slot, address indexed oldRecipient, address indexed newRecipient);
    event SplitterInitialized(address indexed feeSource, bytes32 indexed poolId, address quote, address[] recipients, uint16[] shares);

    error AlreadyInitialized();
    error AmountNotOwed(uint256 requested, uint256 owed);
    error CannotCollect(address to);
    error InexactDebit(uint256 debited, uint256 wanted);
    error InvalidRecipient(address to);
    error InvalidRecipients();
    error MasterCannotBeInitialized();
    error NativeTransferFailed();
    error NotFactory();
    error NothingOwed();
    error NotRecipient();
    error SelfPayment();
    error ShortOfBooked(uint256 held, uint256 booked);
    error UnexpectedNative();
    error ZeroAddress();

    constructor(address factory_) {
        if (factory_ == address(0)) revert ZeroAddress();
        factory = factory_;
        isMaster = true;
    }

    receive() external payable { if (quote != address(0)) revert UnexpectedNative(); }

    function initialize(address feeSource_, bytes32 poolId_, address quote_, address token_, address[] calldata recipients_, uint16[] calldata shares_) external {
        if (isMaster) revert MasterCannotBeInitialized();
        if (msg.sender != factory) revert NotFactory();
        if (feeSource != address(0)) revert AlreadyInitialized();
        if (feeSource_ == address(0) || token_ == address(0)) revert ZeroAddress();
        uint256 n = recipients_.length;
        if (n == 0 || n > MAX_RECIPIENTS || n != shares_.length) revert InvalidRecipients();
        feeSource = feeSource_; poolId = poolId_; quote = quote_; token = token_;
        uint256 sum;
        for (uint256 i; i < n; ++i) {
            address a = recipients_[i];
            if (a == address(0) || a == address(this) || shares_[i] == 0) revert InvalidRecipients();
            for (uint256 k; k < i; ++k) if (_recipients[k] == a) revert InvalidRecipients();
            _recipients.push(a);
            _shares.push(shares_[i]);
            sum += shares_[i];
        }
        if (sum != BPS) revert InvalidRecipients();
        emit SplitterInitialized(feeSource_, poolId_, quote_, recipients_, shares_);
    }

    function distribute() external nonReentrant returns (uint256 amount) {
        try IFeeSource(feeSource).claim(poolId, address(this)) {} catch {
            try IFeeSource(feeSource).claimTab(poolId, address(this), 0) {} catch (bytes memory r) { emit ClaimFailed(r); }
        }
        uint256 held = _held();
        uint256 booked = totalOwed;
        if (held <= booked) return 0;
        amount = held - booked;
        uint256 n = _recipients.length;
        uint256 left = amount;
        for (uint256 i; i < n; ++i) {
            uint256 x = i == n - 1 ? left : amount * _shares[i] / BPS;
            left -= x;
            owed[_recipients[i]] += x;
        }
        totalOwed = held;
        emit Distributed(amount);
    }

    function collect(address to, uint256 amount) external nonReentrant returns (uint256) {
        if (to == address(0)) revert ZeroAddress();
        if (to == address(this)) revert SelfPayment();
        if (to == HOLDERS) revert InvalidRecipient(to);
        uint256 o = owed[msg.sender];
        if (o == 0) revert NothingOwed();
        if (amount == 0) amount = o;
        if (amount > o) revert AmountNotOwed(amount, o);
        uint256 held = _held();
        if (held < totalOwed) revert ShortOfBooked(held, totalOwed);
        owed[msg.sender] = o - amount;
        totalOwed -= amount;
        _send(to, amount);
        emit Collected(msg.sender, to, amount);
        return amount;
    }

    function rotate(address to) external {
        if (to == address(0)) revert ZeroAddress();
        address a = to == HOLDERS ? token : to;
        _check(a);
        uint256 n = _recipients.length;
        uint256 at = n;
        for (uint256 i; i < n; ++i) if (_recipients[i] == msg.sender) { at = i; break; }
        if (at == n) revert NotRecipient();
        for (uint256 i; i < n; ++i) if (_recipients[i] == a) revert InvalidRecipients();
        _recipients[at] = a;
        uint256 o = owed[msg.sender];
        owed[msg.sender] = 0;
        owed[a] += o;
        emit Rotated(at, msg.sender, a);
    }

    function recipients() external view returns (address[] memory) { return _recipients; }
    function shares() external view returns (uint16[] memory) { return _shares; }

    function _held() private view returns (uint256) { return quote == address(0) ? address(this).balance : IERC20(quote).balanceOf(address(this)); }

    function _check(address to) private view {
        if (to == address(0)) revert ZeroAddress();
        if (to == address(this)) revert SelfPayment();
        if (to == feeSource || to == factory || (to == quote)) revert CannotCollect(to);
        if (to == IFeeSource(feeSource).protocolVault() || to == ICustodian(token).custodian()) revert CannotCollect(to);
        if (to != token && (to.codehash == address(this).codehash || to.codehash == token.codehash)) revert CannotCollect(to);
    }

    function _send(address to, uint256 amount) private {
        address q = quote;
        if (q == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert NativeTransferFailed();
            return;
        }
        uint256 before = IERC20(q).balanceOf(address(this));
        IERC20(q).safeTransfer(to, amount);
        uint256 spent = before - IERC20(q).balanceOf(address(this));
        if (spent != amount) revert InexactDebit(spent, amount);
    }
}
