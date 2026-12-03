# BurnLaunch contracts

Token launchpad on Elysium (chain 99901), built on Uniswap v4 pools. Live at [elysium.burnlaunch.xyz](https://elysium.burnlaunch.xyz).

One transaction creates a coin, opens its pool and places the supply as liquidity held by the hook. The hook has no function that removes that liquidity.

## Contracts

| Contract | What it does |
|---|---|
| `LaunchFactory` | Launches coins from published fee tiers. Runs behind an upgradeable ERC-1967 proxy |
| `LaunchHook` | Uniswap v4 hook: trading fees, anti-snipe fee, liquidity, creator and platform claims |
| `LaunchToken` | ERC-20 cloned for every coin, with optional rewards to holders |
| `FeeSplitter` | Cloned when creator fees are split between several recipients |
| `LaunchRouter` | Swaps |
| `LaunchLens` | Read-only helper for apps |
| `LaunchpadRegistry`, `QuoteRegistry` | Address book, and the list of tokens coins can be paired with |
| `ProtocolFeeVault` | Holds the platform share of fees and divides it into lanes |
| `FeeMarket`, `RouteFiller`, `BuybackFiller` | Optional sales of platform fees |
| `V4` | Uniswap v4 types and helpers |
| `QuantumVault` | Locks coins behind the wallet **and** a Winternitz one-time signature (hash-based, quantum-safe), and pays lockers their share of fees. No owner |
| `QuantumLauncher` | Quantum Launch: creator fees 50% to holders, 50% to the Quantum Vault; the dev buy is locked in the vault for the creator. No owner |
| `Winternitz` | On-chain verifier for Winternitz one-time signatures (w = 16, keccak256) |

Addresses: [`deployments/elysium.json`](deployments/elysium.json). All of them are verified on Sourcify as exact matches.

## Quantum Launch

A Quantum Launch is a normal coin launched through `QuantumLauncher`. Its creator fees are split 50% to every holder and 50% to `QuantumVault`, and the creator's first buy is deposited into the vault, optionally time-locked.

`QuantumVault` releases coins only when the caller is the owner's wallet **and** supplies a valid Winternitz one-time signature (w = 16, keccak256, 67 chains) over the exact request: token, amount, recipient, nonce and the next key. Winternitz signatures rely only on the hash function, so a quantum computer that recovers a wallet's ECDSA key still cannot withdraw. Each key signs once; every withdrawal commits the next key. The browser builds the key from a wallet signature plus a passphrase (PBKDF2); losing the passphrase locks the coins for good. Verifying a signature costs about 122,000 gas.

The vault and the launcher have no owner, no admin, no upgrade and no fee.

## Build and check against the chain

Needs [Foundry](https://getfoundry.sh) and Node 18 or newer.

```sh
git clone --depth 1 --branch v5.6.1 https://github.com/OpenZeppelin/openzeppelin-contracts lib/openzeppelin-contracts
git clone --depth 1 --branch v5.6.1 https://github.com/OpenZeppelin/openzeppelin-contracts-upgradeable lib/openzeppelin-contracts-upgradeable
forge build
node scripts/verify.mjs
```

`verify.mjs` compares your build with the code on Elysium. Immutable values and the metadata trailer are left out of the comparison.

## Trust and risks

**These contracts have not been audited by a third party.** Read [SECURITY.md](SECURITY.md) for what the owner can change. The short version: one key owns the system, and the factory can be upgraded without a delay.

## License

MIT, see [LICENSE](LICENSE). Third-party code is listed in [NOTICE](NOTICE).
