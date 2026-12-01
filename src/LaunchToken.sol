// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface ILaunchHookForToken {
    function quoteOf(bytes32) external view returns (address);
    function recipientOf(bytes32) external view returns (address);
    function claim(bytes32, address) external returns (uint256);
    function claimTab(bytes32, address, uint256) external returns (uint256);
    function currentFeeRate(bytes32, address) external view returns (uint256);
    function currentBuyFeeRate(bytes32) external view returns (uint256);
}
interface ISplitterForToken {
    function distribute() external returns (uint256);
    function owed(address) external view returns (uint256);
    function collect(address, uint256) external returns (uint256);
}

contract LaunchToken is ERC20Upgradeable, ReentrancyGuardTransient {
    using Math for uint256;

    struct Socials { string telegram; string twitter; string discord; string website; string extra; }
    struct Profile { string logo; string description; Socials socials; }
    struct RewardTerms { uint32 streamDuration; uint16 pushBountyBps; uint128 pushFloor; }
    struct Account { uint256 index; uint256 accrued; }

    uint256 public constant GENERATION = 2;
    uint256 public constant PIPS_PER_BP = 100;
    uint256 public constant PUSH_GAS = 50_000;
    uint256 public constant PUSH_GATE = 20;
    uint256 public constant LANE_GAS = 1_000_000;
    uint32 public constant MIN_STREAM = 600;
    uint32 public constant MAX_STREAM = 2_592_000;
    uint16 public constant MAX_PUSH_BOUNTY_BPS = 500;
    address public constant HOLDERS = address(1);
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 private constant SCALE = 1e9;

    address public immutable factory;
    address public immutable hook;
    address public immutable custodian;

    address public creator;
    bytes32 public poolId;
    uint256 public launchBlock;
    string private _uri;
    string public logo;
    string public description;
    Socials private _socials;
    address public rewardAsset;
    uint32 public streamDuration;
    uint16 public pushBountyBps;
    uint128 public pushFloor;
    uint256 public rewardIndex;
    uint64 public periodFinish;
    uint64 public lastUpdate;
    uint128 public rewardRate;
    uint256 public parkedRewards;
    uint256 private _dust; // scaled remainder, below SCALE
    uint256 public totalRewardsReceived;
    uint256 public totalRewardsClaimed;
    mapping(address => Account) private _accounts;

    event ReceiptParked(uint256 received, uint256 parked);
    event ReleaseParked(uint256 amount);
    event RewardsClaimed(address indexed holder, uint256 amount);
    event RewardsCredited(address indexed pusher, uint256 fee);
    event RewardsDistributed(uint256 received, uint256 streaming, uint64 periodFinish);
    event RewardsPushed(address indexed holder, address indexed by, uint256 amount, uint256 bounty);
    event RewardsPushSkipped(address indexed holder, uint256 amount);

    error AlreadyLaunched();
    error InexactPayment();
    error InvalidRecipient(address to);
    error InvalidRewardTerms();
    error NotFactory();
    error NotLaunched();
    error PaymentFailed();
    error SelfPayment();
    error StreamTooLarge();
    error UnexpectedNative();
    error ZeroAddress();

    constructor(address hook_, address factory_, address custodian_) {
        if (factory_ == address(0) || hook_ == address(0) || custodian_ == address(0)) revert ZeroAddress();
        (factory, hook, custodian) = (factory_, hook_, custodian_);
        _disableInitializers();
    }

    receive() external payable { if (poolId == 0 || rewardAsset != address(0)) revert UnexpectedNative(); }

    function initialize(string calldata name_, string calldata symbol_, string calldata metadataURI_, address creator_, uint256 supply, address mintTo) external initializer {
        _init(name_, symbol_, metadataURI_, creator_, supply, mintTo);
    }

    function initialize(string calldata name_, string calldata symbol_, string calldata metadataURI_, address creator_, uint256 supply, address mintTo, Profile calldata profile) external initializer {
        logo = profile.logo;
        description = profile.description;
        _socials = profile.socials;
        _init(name_, symbol_, metadataURI_, creator_, supply, mintTo);
    }

    function _init(string calldata name_, string calldata symbol_, string calldata uri, address creator_, uint256 supply, address mintTo) private {
        if (msg.sender != factory) revert NotFactory();
        if (creator_ == address(0) || mintTo == address(0)) revert ZeroAddress();
        __ERC20_init(name_, symbol_);
        creator = creator_;
        _uri = uri;
        _mint(mintTo, supply);
    }

    function initializePool(bytes32 poolId_, RewardTerms calldata terms) external {
        if (msg.sender != factory) revert NotFactory();
        if (poolId != 0) revert AlreadyLaunched();
        if (poolId_ == 0) revert NotLaunched();
        if (terms.streamDuration < MIN_STREAM || terms.streamDuration > MAX_STREAM || terms.pushBountyBps > MAX_PUSH_BOUNTY_BPS) revert InvalidRewardTerms();
        poolId = poolId_;
        launchBlock = block.number;
        rewardAsset = ILaunchHookForToken(hook).quoteOf(poolId_);
        streamDuration = terms.streamDuration;
        pushBountyBps = terms.pushBountyBps;
        pushFloor = terms.pushFloor;
    }

    // ---- rewards ----

    function distribute() external nonReentrant returns (uint256 received) {
        bytes32 id = poolId;
        if (id == 0) revert NotLaunched();
        address r = ILaunchHookForToken(hook).recipientOf(id);
        if (r == address(this)) {
            try ILaunchHookForToken(hook).claim(id, address(this)) {} catch {
                try ILaunchHookForToken(hook).claimTab(id, address(this), 0) {} catch {}
            }
        } else if (r.code.length != 0) {
            (bool ok, bytes memory d) = r.call{gas: LANE_GAS}(abi.encodeCall(ISplitterForToken.distribute, ()));
            (ok, d) = r.staticcall{gas: LANE_GAS}(abi.encodeCall(ISplitterForToken.owed, (address(this))));
            if (ok && d.length >= 32 && abi.decode(d, (uint256)) != 0) (ok,) = r.call{gas: LANE_GAS}(abi.encodeCall(ISplitterForToken.collect, (address(this), 0)));
        }
        _accrue();
        uint256 held = _held();
        uint256 booked = totalRewardsReceived - totalRewardsClaimed;
        received = held - booked;
        totalRewardsReceived += received;
        if (totalRewardsReceived > type(uint128).max) revert StreamTooLarge();
        uint256 pot = received + parkedRewards;
        if (pot == 0) return 0;
        uint256 left = _remaining();
        if (pot < left / 100) {
            parkedRewards = pot;
            emit ReceiptParked(received, pot);
            return received;
        }
        uint256 scaled = _dust + (block.timestamp < periodFinish ? uint256(rewardRate) * (periodFinish - block.timestamp) : 0);
        _dust = scaled % SCALE;
        uint256 total = pot + scaled / SCALE;
        uint256 cap = uint256(type(uint128).max) * streamDuration / SCALE;
        uint256 over = total > cap ? total - cap : 0;
        total -= over;
        parkedRewards = over;
        rewardRate = uint128(total * SCALE / streamDuration);
        lastUpdate = uint64(block.timestamp);
        periodFinish = uint64(block.timestamp + streamDuration);
        emit RewardsDistributed(received, total, periodFinish);
    }

    function claimRewards() external returns (uint256) { return _claim(msg.sender); }
    function claimRewards(address to) external returns (uint256 amount) { return _claim(to); }

    function _claim(address to) private nonReentrant returns (uint256 amount) {
        if (to == address(0)) revert ZeroAddress();
        if (to == address(this)) revert SelfPayment();
        if (to == HOLDERS) revert InvalidRecipient(to);
        _accrue();
        _settle(msg.sender);
        amount = _accounts[msg.sender].accrued >> 128;
        if (amount == 0) return 0;
        _accounts[msg.sender].accrued -= amount << 128;
        totalRewardsClaimed += amount;
        address q = rewardAsset;
        if (!_pay(q, to, amount, gasleft())) revert PaymentFailed();
        emit RewardsClaimed(msg.sender, amount);
    }

    function pushRewards(address[] calldata holders) external nonReentrant returns (uint256 pushed, uint256 bounty) {
        _accrue();
        uint256 floor = pushFloor;
        for (uint256 i; i < holders.length; ++i) {
            address h = holders[i];
            if (!_pushable(h)) continue;
            _settle(h);
            uint256 amount = _accounts[h].accrued >> 128;
            if (amount == 0 || amount < floor * PUSH_GATE) continue;
            uint256 fee = amount * pushBountyBps / 10_000;
            if (fee < floor) fee = floor;
            _accounts[h].accrued -= amount << 128;
            totalRewardsClaimed += amount - fee;
            if (!_pay(rewardAsset, h, amount - fee, PUSH_GAS)) {
                _accounts[h].accrued += amount << 128;
                totalRewardsClaimed -= amount - fee;
                emit RewardsPushSkipped(h, amount);
                continue;
            }
            pushed += amount - fee;
            bounty += fee;
            emit RewardsPushed(h, msg.sender, amount - fee, fee);
        }
        if (bounty == 0) return (pushed, bounty);
        totalRewardsClaimed += bounty;
        if (!_pay(rewardAsset, msg.sender, bounty, gasleft())) {
            totalRewardsClaimed -= bounty;
            _accounts[msg.sender].accrued += bounty << 128;
            emit RewardsCredited(msg.sender, bounty);
        }
    }

    function earned(address holder) public view returns (uint256) {
        if (isExcluded(holder)) return _accounts[holder].accrued >> 128;
        (uint256 scaled,) = _pending();
        uint256 e = eligibleSupply();
        uint256 idx = rewardIndex + (e == 0 ? 0 : scaled.mulDiv(1 << 128, e * SCALE));
        return (_accounts[holder].accrued + balanceOf(holder) * (idx - _accounts[holder].index)) >> 128;
    }

    function streaming() external view returns (uint256 remaining, uint256 perSecond, uint256 unplaced) {
        remaining = _remaining();
        perSecond = block.timestamp < periodFinish ? rewardRate / SCALE : 0;
        (uint256 scaled,) = _pending();
        unplaced = parkedRewards + (eligibleSupply() == 0 ? (scaled + _dust) / SCALE : 0);
    }

    function eligibleSupply() public view returns (uint256) {
        return totalSupply() - balanceOf(custodian) - balanceOf(hook) - balanceOf(address(this)) - balanceOf(DEAD) - balanceOf(HOLDERS);
    }

    function isExcluded(address a) public view returns (bool) { return a == custodian || a == hook || a == address(this) || a == DEAD || a == HOLDERS; }

    function _remaining() private view returns (uint256) { return block.timestamp < periodFinish ? uint256(rewardRate) * (periodFinish - block.timestamp) / SCALE : 0; }

    function _pending() private view returns (uint256 scaled, uint64 to) {
        to = block.timestamp < periodFinish ? uint64(block.timestamp) : periodFinish;
        if (to > lastUpdate) scaled = uint256(rewardRate) * (to - lastUpdate);
    }

    function _accrue() private {
        (uint256 scaled, uint64 to) = _pending();
        if (to <= lastUpdate) return;
        lastUpdate = to;
        if (scaled == 0) return;
        uint256 e = eligibleSupply();
        if (e == 0) {
            scaled += _dust;
            uint256 released = scaled / SCALE;
            _dust = scaled % SCALE;
            if (released == 0) return;
            parkedRewards += released;
            emit ReleaseParked(released);
        } else {
            rewardIndex += scaled.mulDiv(1 << 128, e * SCALE);
        }
    }

    function _settle(address a) private {
        if (a == address(0) || isExcluded(a)) return;
        Account storage x = _accounts[a];
        uint256 idx = rewardIndex;
        if (x.index == idx) return;
        x.accrued += balanceOf(a) * (idx - x.index);
        x.index = idx;
    }

    function _pushable(address a) private view returns (bool) {
        if (a == address(0) || isExcluded(a)) return false;
        bytes memory c = a.code;
        return c.length == 0 || (c.length == 23 && bytes3(c) == 0xef0100);
    }

    function _held() private view returns (uint256) { return rewardAsset == address(0) ? address(this).balance : IERC20(rewardAsset).balanceOf(address(this)); }

    function _pay(address q, address to, uint256 amount, uint256 gas_) private returns (bool ok) {
        uint256 had = _held();
        if (q == address(0)) {
            assembly ("memory-safe") { ok := call(gas_, to, amount, 0, 0, 0, 0) }
        } else {
            (ok,) = q.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        }
        if (!ok) return false;
        uint256 spent = had - _held();
        if (spent == 0) return false;
        if (spent != amount) revert InexactPayment();
    }

    function _update(address from, address to, uint256 value) internal override {
        _accrue();
        _settle(from);
        _settle(to);
        super._update(from, to, value);
    }

    // ---- token surface ----

    function burn(uint256 amount) external { _burn(msg.sender, amount); }
    function deployer() external view returns (address) { return creator; }
    function contractURI() external view returns (string memory) { return _uri; }
    function tokenURI() external view returns (string memory) { return _uri; }
    function metaURI() external view returns (string memory) { return _uri; }
    function socials() external view returns (Socials memory) { return _socials; }
    function getTokenInfo() external view returns (address, string memory, string memory, Socials memory) { return (creator, logo, description, _socials); }
    function taxRatePips() public view returns (uint256) { return ILaunchHookForToken(hook).currentFeeRate(poolId, address(0)); }
    function taxBps() external view returns (uint24) { return uint24(Math.ceilDiv(taxRatePips(), PIPS_PER_BP)); }
    function sellTaxRate() external view returns (uint256) { return Math.ceilDiv(taxRatePips(), PIPS_PER_BP); }
    function buyTaxRate() external view returns (uint256) { return Math.ceilDiv(ILaunchHookForToken(hook).currentBuyFeeRate(poolId), PIPS_PER_BP); }
}
