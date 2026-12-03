# Security

## Status

Not audited by a third party. Use at your own risk.

## What the owner can do

The owner is a single key, `0x227a6b368040c7A30ab32C18B69bcCf793Fc09D7`. There is no timelock and no multisig: the treasury Safe is 1 of 1 with the same owner.

- **Factory:** upgrade the implementation, pause launches, set the launch fee and its recipient, publish fee tiers and module sets, turn tiers on or off, change the quote registry.
- **Hook:** lower a pool's platform fee (never raise it), and change the vault that receives platform fees.
- **Vault and fee market:** set lanes, shares and converter, raise floors, open and configure fee sales.
- **Registries:** change listed addresses, add hooks and pair tokens, turn pair tokens on or off.

The hook, the coin clones and the splitter clones are not behind upgradeable proxies. A factory upgrade changes the factory, which the hook trusts to register and seed new pools.

## What a fee recipient can do

The current fee recipient of a coin can pass its fees to another address, lower the trading fee down to the tier minimum, or lock it. Pointing fees at holders locks the fee and cannot be undone.

## Reporting a problem

Please report privately through GitHub: Security tab, "Report a vulnerability". Do not open a public issue for something that can be exploited.

## Quantum Launch contracts

`QuantumVault` and `QuantumLauncher` have no owner, no admin and no upgrade path. Nobody, including BurnLaunch, can move coins out of the vault: a withdrawal needs the depositor's wallet and their Winternitz signature. A lost passphrase cannot be recovered or reset. Rewards can be claimed with the wallet alone and are always paid to that wallet.
