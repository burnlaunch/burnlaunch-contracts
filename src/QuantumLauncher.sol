// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

interface IQLToken {
    struct Socials { string telegram; string twitter; string discord; string website; string extra; }
    struct Profile { string logo; string description; Socials socials; }
}

interface IQLFactory {
    struct Permit { uint256 deadline; uint8 v; bytes32 r; bytes32 s; }
    struct LaunchParams {
        string name; string symbol; string metadataURI; IQLToken.Profile profile; uint256 configId; uint256 supply; bytes32 salt;
        address[] feeRecipients; uint16[] feeShares; uint256 firstBuyAmount; uint256 firstBuyMinOut; Permit permit;
    }
    function launch(LaunchParams calldata p) external payable returns (address token, bytes32 poolId);
    function launchFee() external view returns (uint256);
}

interface IQLVault {
    function keys(address user) external view returns (bytes32 pkHash, bytes32 seed, uint64 nonce);
    function depositFor(address user, address token, uint256 amount, uint64 lockUntil) external;
}

/// @title BurnLaunch Quantum Launcher
/// @notice Launches a coin on the BurnLaunch factory as a "Quantum Launch":
///         - creator fees are split 50% to every holder of the coin and 50% to the Quantum Vault,
///           where they are shared only among people who lock the coin behind a quantum-safe key;
///         - an optional dev buy goes straight into the vault for the creator, optionally time-locked.
///         The launcher keeps nothing: no owner, no admin, no fee, no funds held between calls.
contract QuantumLauncher is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    address public constant HOLDERS = address(1);
    uint16 public constant HOLDERS_SHARE = 5_000; // bps of creator fees to all holders
    uint16 public constant VAULT_SHARE = 5_000;   // bps of creator fees to Quantum Vault lockers

    IQLFactory public immutable factory;
    IQLVault public immutable vault;

    struct Coin {
        string name; string symbol; string metadataURI; IQLToken.Profile profile;
        uint256 configId; uint256 supply; bytes32 salt;
    }

    event QuantumLaunched(address indexed token, address indexed creator, bytes32 indexed poolId, uint256 devBuyIn, uint256 devBuyLocked, uint64 lockedUntil);

    error NeedVaultKey();
    error ZeroAddress();
    error NativeOnlyForNativeQuote();

    constructor(address factory_, address vault_) {
        if (factory_ == address(0) || vault_ == address(0)) revert ZeroAddress();
        factory = IQLFactory(factory_);
        vault = IQLVault(vault_);
    }

    /// @notice Launch a Quantum coin. For a HYPE-quoted config, send launchFee + dev buy as msg.value.
    ///         For a token-quoted config (e.g. KNTQ), approve this contract for `devBuyQuote` first.
    /// @param quote        the config's quote token (address(0) for HYPE); must match the config
    /// @param devBuyQuote  amount of quote to spend on the dev buy (0 = none)
    /// @param minOut       slippage floor for the dev buy
    /// @param lockUntil    unix time the dev bag stays locked in the vault (0 = no time lock)
    function launch(Coin calldata c, address quote, uint256 devBuyQuote, uint256 minOut, uint64 lockUntil)
        external payable nonReentrant returns (address token, bytes32 poolId)
    {
        if (devBuyQuote != 0) {
            (bytes32 pk,,) = vault.keys(msg.sender);
            if (pk == 0) revert NeedVaultKey();
        }
        uint256 fee = factory.launchFee();
        uint256 value;
        if (quote == address(0)) {
            value = msg.value; // factory checks msg.value == launchFee + devBuyQuote
        } else {
            if (msg.value != fee) revert NativeOnlyForNativeQuote();
            value = fee;
            if (devBuyQuote != 0) {
                IERC20(quote).safeTransferFrom(msg.sender, address(this), devBuyQuote);
                IERC20(quote).forceApprove(address(factory), devBuyQuote);
            }
        }

        address[] memory r = new address[](2);
        uint16[] memory s = new uint16[](2);
        r[0] = HOLDERS; s[0] = HOLDERS_SHARE;
        r[1] = address(vault); s[1] = VAULT_SHARE;

        IQLFactory.LaunchParams memory p;
        p.name = c.name; p.symbol = c.symbol; p.metadataURI = c.metadataURI; p.profile = c.profile;
        p.configId = c.configId; p.supply = c.supply;
        p.salt = keccak256(abi.encode(msg.sender, c.salt)); // per-creator salt: nobody can front-run your address
        p.feeRecipients = r; p.feeShares = s;
        p.firstBuyAmount = devBuyQuote; p.firstBuyMinOut = minOut;

        (token, poolId) = factory.launch{value: value}(p);

        uint256 got;
        if (devBuyQuote != 0) {
            got = IERC20(token).balanceOf(address(this));
            IERC20(token).forceApprove(address(vault), got);
            vault.depositFor(msg.sender, token, got, lockUntil);
        }
        emit QuantumLaunched(token, msg.sender, poolId, devBuyQuote, got, lockUntil);
    }
}
