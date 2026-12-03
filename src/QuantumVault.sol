// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Winternitz} from "./Winternitz.sol";

interface IQuantumToken {
    function poolId() external view returns (bytes32);
    function rewardAsset() external view returns (address);
    function claimRewards(address to) external returns (uint256);
}
interface IQuantumHook { function recipientOf(bytes32 poolId) external view returns (address); }
interface IQuantumSplitter {
    function distribute() external returns (uint256);
    function owed(address recipient) external view returns (uint256);
    function collect(address to, uint256 amount) external returns (uint256);
}

/// @title BurnLaunch Quantum Vault
/// @notice Lock tokens behind TWO keys: your normal wallet (msg.sender) AND a Winternitz one-time
///         signature, which is hash-based and therefore not breakable by a quantum computer.
///         A quantum attacker who recovers a wallet's ECDSA key still cannot withdraw.
///         The hash key is single-use: every withdrawal commits the next key inside the signed message.
/// @dev    Fees: a locked BurnLaunch coin keeps earning its holder rewards (the vault holds it), and a
///         Quantum Launch coin also routes a share of its creator fees to this vault. Both are paid
///         out pro rata to the depositors of that coin, in the coin's reward asset (its quote).
///         No owner, no admin, no upgrade, no fee. Losing the hash key locks the funds forever.
contract QuantumVault is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    bytes32 public constant WITHDRAW_TYPE = keccak256("BurnLaunch QuantumVault v1 withdraw");
    bytes32 public constant ROTATE_TYPE = keccak256("BurnLaunch QuantumVault v1 rotate");
    uint256 public constant MAX_LOCK = 4 * 365 days;
    uint256 private constant ACC = 1e36;

    /// @notice the LaunchHook of the BurnLaunch factory (used to find a coin's fee splitter)
    address public immutable hook;

    struct Key { bytes32 pkHash; bytes32 seed; uint64 nonce; }
    struct Position { uint256 amount; uint256 debt; uint256 pending; uint64 lockedUntil; }
    struct Pool { uint256 total; uint256 acc; uint256 carry; address rewardAsset; bool known; bool rewards; }

    mapping(address user => Key) public keys;
    mapping(address token => mapping(address user => Position)) public positions;
    mapping(address token => Pool) public pools;

    event KeySet(address indexed user, bytes32 pkHash, bytes32 seed);
    event KeyRotated(address indexed user, uint64 nonce, bytes32 pkHash, bytes32 seed);
    event Deposited(address indexed token, address indexed user, address indexed from, uint256 amount, uint64 lockedUntil);
    event Withdrawn(address indexed token, address indexed user, address to, uint256 amount);
    event Harvested(address indexed token, address asset, uint256 amount);
    event RewardsClaimed(address indexed token, address indexed user, address asset, uint256 amount);

    error KeyAlreadySet();
    error NoKey();
    error BadKey();
    error BadSignature();
    error Locked(uint64 until);
    error LockTooLong();
    error Insufficient(uint256 have, uint256 want);
    error ZeroAmount();
    error ZeroAddress();
    error PaymentFailed();

    constructor(address hook_) {
        if (hook_ == address(0)) revert ZeroAddress();
        hook = hook_;
    }

    receive() external payable {}

    // ---- keys ----

    /// @notice Register your first hash key (only once; afterwards keys change only with a hash signature).
    function setKey(bytes32 pkHash, bytes32 seed) external {
        if (keys[msg.sender].pkHash != 0) revert KeyAlreadySet();
        if (pkHash == 0) revert BadKey();
        keys[msg.sender] = Key(pkHash, seed, 0);
        emit KeySet(msg.sender, pkHash, seed);
    }

    /// @notice Replace your hash key without withdrawing (signed with the current key).
    function rotateKey(bytes32 nextPkHash, bytes32 nextSeed, bytes32[67] calldata sig) external {
        Key storage k = keys[msg.sender];
        _checkNext(k, nextPkHash);
        bytes32 digest = keccak256(abi.encode(ROTATE_TYPE, block.chainid, address(this), msg.sender, k.nonce, nextPkHash, nextSeed));
        _use(k, digest, sig, nextPkHash, nextSeed, msg.sender);
    }

    // ---- deposits ----

    /// @notice Lock `amount` of `token` for yourself. Optional time lock (unix seconds, 0 = none).
    function deposit(address token, uint256 amount, uint64 lockUntil) external nonReentrant {
        _deposit(msg.sender, msg.sender, token, amount, lockUntil);
    }

    /// @notice Lock tokens for `user` (used by the Quantum Launcher for dev buys). `user` must have a key.
    function depositFor(address user, address token, uint256 amount, uint64 lockUntil) external nonReentrant {
        _deposit(msg.sender, user, token, amount, lockUntil);
    }

    function _deposit(address from, address user, address token, uint256 amount, uint64 lockUntil) private {
        if (amount == 0) revert ZeroAmount();
        if (keys[user].pkHash == 0) revert NoKey();
        if (lockUntil > block.timestamp + MAX_LOCK) revert LockTooLong();
        _harvest(token);
        Pool storage p = pools[token];
        Position storage pos = positions[token][user];
        _settle(p, pos);
        uint256 before = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(from, address(this), amount);
        uint256 got = IERC20(token).balanceOf(address(this)) - before;
        pos.amount += got;
        p.total += got;
        pos.debt = pos.amount * p.acc / ACC;
        if (lockUntil > pos.lockedUntil) pos.lockedUntil = lockUntil;
        // fees that arrived while nobody was locked go to the first depositor
        if (p.carry != 0 && p.total == got) { pos.pending += p.carry; p.carry = 0; }
        emit Deposited(token, user, from, got, pos.lockedUntil);
    }

    // ---- withdrawals: wallet + hash signature ----

    /// @notice Withdraw `amount` of `token` to `to`. Needs msg.sender to be the owner AND a valid hash
    ///         signature over this exact request, which also names the next key.
    function withdraw(address token, uint256 amount, address to, bytes32 nextPkHash, bytes32 nextSeed, bytes32[67] calldata sig) external nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        Key storage k = keys[msg.sender];
        _checkNext(k, nextPkHash);
        Position storage pos = positions[token][msg.sender];
        if (block.timestamp < pos.lockedUntil) revert Locked(pos.lockedUntil);
        if (amount > pos.amount) revert Insufficient(pos.amount, amount);
        bytes32 digest = withdrawDigest(msg.sender, token, amount, to, k.nonce, nextPkHash, nextSeed);
        _use(k, digest, sig, nextPkHash, nextSeed, msg.sender);
        _harvest(token);
        Pool storage p = pools[token];
        _settle(p, pos);
        pos.amount -= amount;
        p.total -= amount;
        pos.debt = pos.amount * p.acc / ACC;
        IERC20(token).safeTransfer(to, amount);
        emit Withdrawn(token, msg.sender, to, amount);
    }

    function withdrawDigest(address user, address token, uint256 amount, address to, uint64 nonce, bytes32 nextPkHash, bytes32 nextSeed) public view returns (bytes32) {
        return keccak256(abi.encode(WITHDRAW_TYPE, block.chainid, address(this), user, token, amount, to, nonce, nextPkHash, nextSeed));
    }

    function rotateDigest(address user, uint64 nonce, bytes32 nextPkHash, bytes32 nextSeed) external view returns (bytes32) {
        return keccak256(abi.encode(ROTATE_TYPE, block.chainid, address(this), user, nonce, nextPkHash, nextSeed));
    }

    function _checkNext(Key storage k, bytes32 nextPkHash) private view {
        if (k.pkHash == 0) revert NoKey();
        if (nextPkHash == 0 || nextPkHash == k.pkHash) revert BadKey();
    }

    function _use(Key storage k, bytes32 digest, bytes32[67] calldata sig, bytes32 nextPkHash, bytes32 nextSeed, address user) private {
        if (!Winternitz.verify(k.pkHash, k.seed, digest, sig)) revert BadSignature();
        k.pkHash = nextPkHash;
        k.seed = nextSeed;
        uint64 n = ++k.nonce;
        emit KeyRotated(user, n, nextPkHash, nextSeed);
    }

    // ---- rewards ----

    /// @notice Pull the fees this vault is owed for `token` (holder rewards + fee-split share) and book them.
    function harvest(address token) external nonReentrant { _harvest(token); }

    /// @notice Pay your share of `token`'s fees to yourself (wallet signature only: rewards can only go to you).
    function claimRewards(address token) external nonReentrant returns (uint256 amount) {
        _harvest(token);
        Pool storage p = pools[token];
        Position storage pos = positions[token][msg.sender];
        _settle(p, pos);
        amount = pos.pending;
        if (amount == 0) return 0;
        pos.pending = 0;
        _pay(p.rewardAsset, msg.sender, amount);
        emit RewardsClaimed(token, msg.sender, p.rewardAsset, amount);
    }

    function pendingRewards(address token, address user) external view returns (uint256) {
        Pool storage p = pools[token];
        Position storage pos = positions[token][user];
        return pos.pending + pos.amount * p.acc / ACC - pos.debt;
    }

    function _settle(Pool storage p, Position storage pos) private {
        uint256 accrued = pos.amount * p.acc / ACC;
        if (accrued > pos.debt) pos.pending += accrued - pos.debt;
        pos.debt = accrued;
    }

    function _harvest(address token) private {
        Pool storage p = pools[token];
        if (!p.known) {
            p.known = true;
            // Only BurnLaunch-style coins pay rewards; any other ERC20 can still be locked.
            if (token.code.length != 0) {
                try IQuantumToken(token).rewardAsset() returns (address a) { p.rewardAsset = a; p.rewards = true; } catch {}
            }
        }
        if (!p.rewards) return;
        address asset = p.rewardAsset;
        uint256 before = _balance(asset);
        try IQuantumToken(token).claimRewards(address(this)) {} catch {}
        bytes32 pid;
        try IQuantumToken(token).poolId() returns (bytes32 x) { pid = x; } catch {}
        if (pid != 0) {
            address r;
            try IQuantumHook(hook).recipientOf(pid) returns (address x) { r = x; } catch {}
            if (r != address(0) && r.code.length != 0) {
                try IQuantumSplitter(r).distribute() {} catch {}
                uint256 o;
                try IQuantumSplitter(r).owed(address(this)) returns (uint256 x) { o = x; } catch {}
                if (o != 0) { try IQuantumSplitter(r).collect(address(this), o) {} catch {} }
            }
        }
        uint256 got = _balance(asset) - before;
        if (got == 0) return;
        if (p.total == 0) p.carry += got;
        else { p.acc += (got + p.carry) * ACC / p.total; p.carry = 0; }
        emit Harvested(token, asset, got);
    }

    function _balance(address asset) private view returns (uint256) {
        return asset == address(0) ? address(this).balance : IERC20(asset).balanceOf(address(this));
    }

    function _pay(address asset, address to, uint256 amount) private {
        if (asset == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert PaymentFailed();
        } else {
            IERC20(asset).safeTransfer(to, amount);
        }
    }
}
