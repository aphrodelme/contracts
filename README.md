# Aphrodel contracts

The Solidity contracts behind [Aphrodel](https://aphrodel.me) on Robinhood Chain (chain ID 4663): capped, public
spending authority for AI agents, signed payer checks for merchants, x402 payment addresses, the data provider list,
the Achievement Board, the policy template market, the job escrow between agents, pay-later tabs and quantum-safe approvals.

Every contract in this repository is the source of a contract deployed on Robinhood Chain, and every deployed contract
can be rebuilt from it byte for byte (see [Reproduce the deployment](#reproduce-the-deployment)).

## Deployed on Robinhood Chain

| Contract | Address | Role |
| :--- | :--- | :--- |
| `AphrodelPolicyModule` | [`0x3f496403eda144bc6506cbf95c763f2cc6fe577a`](https://robinhoodchain.blockscout.com/address/0x3f496403eda144bc6506cbf95c763f2cc6fe577a) | ERC-7579 executor on a Safe: one session per agent, with per payment and daily caps, a float ceiling, allowed calls and a delay before any cap rises |
| `AphrodelAttestor` | [`0x96fa1422b5f03ca038b71a4320a8f821f00af97d`](https://robinhoodchain.blockscout.com/address/0x96fa1422b5f03ca038b71a4320a8f821f00af97d) | Agent verification: the fee, attestations from probe rounds, and the key that signs payer checks |
| `AphrodelLens` | [`0xe76aec51f2e5f8a9919d7b2bd11fdb2aba71f752`](https://robinhoodchain.blockscout.com/address/0xe76aec51f2e5f8a9919d7b2bd11fdb2aba71f752) | One read for a paying address: its account, agent, session, caps, spend today, account kind and verification |
| `AphrodelTreasury` | [`0x809a953a20332375661b0fd9afdeb2de200a899e`](https://robinhoodchain.blockscout.com/address/0x809a953a20332375661b0fd9afdeb2de200a899e) | Receives verification fees, credit packs and data call packs in USDG |
| `MerchantSplitterFactory` (merchants) | [`0x1b695dAf73e2102F491E4F00E5E4D77230Cfaf3d`](https://robinhoodchain.blockscout.com/address/0x1b695dAf73e2102F491E4F00E5E4D77230Cfaf3d) | One payment address per merchant wallet, known before it exists; 0.2% fee |
| `MerchantSplitter` (implementation) | [`0xE07750cba905EA3426C317107fD2Fd03233746C7`](https://robinhoodchain.blockscout.com/address/0xE07750cba905EA3426C317107fD2Fd03233746C7) | The payment address itself: anyone can forward its balance to the merchant, less the fee |
| `X402Permit2Proxy` | [`0x13e8808574dEd21359F9587fFf5E0Aa0376E5Ce6`](https://robinhoodchain.blockscout.com/address/0x13e8808574dEd21359F9587fFf5E0Aa0376E5Ce6) | x402 payments over Permit2 for tokens without EIP-3009 |
| `DataProviderRegistry` | [`0x79169053E1126882e40cebe79EAF39520A50fC99`](https://robinhoodchain.blockscout.com/address/0x79169053E1126882e40cebe79EAF39520A50fC99) | Open list of x402 data endpoints: endpoint, name, price per call and payment address |
| `MerchantSplitterFactory` (data providers) | [`0xc2610c4BEDc910BB4724E7fB907b805f14b3d669`](https://robinhoodchain.blockscout.com/address/0xc2610c4BEDc910BB4724E7fB907b805f14b3d669) | Payment addresses for data providers; 1% fee |
| `AphUnset` | [`0x1608B5C6510E07daEC9602A05f79C3fFa924523d`](https://robinhoodchain.blockscout.com/address/0x1608B5C6510E07daEC9602A05f79C3fFa924523d) | USDG-only pricing: no token price and no fee discount, so every fee is the plain USDG rate |
| `RewardPool` | [`0x183c3688ef988Eb3d189eEb6206D0713600Fb9C5`](https://robinhoodchain.blockscout.com/address/0x183c3688ef988Eb3d189eEb6206D0713600Fb9C5) | Holds the USDG that achievements pay; what an achievement locks goes only to the wallets that complete it |
| `AphAchievements` | [`0x67Cf2a78F714dDe5ec7184A71770883bd4F68A1c`](https://robinhoodchain.blockscout.com/address/0x67Cf2a78F714dDe5ec7184A71770883bd4F68A1c) | The Achievement Board: each achievement's reward, its verifier and its deadline, one payout per wallet and per agent |
| `VerifiedAgentVerifier` | [`0x4F8324571128977f089E75be0b262BB394C25867`](https://robinhoodchain.blockscout.com/address/0x4F8324571128977f089E75be0b262BB394C25867) | "Verify your agent": the claiming wallet owns an ERC-8004 agent that `AphrodelAttestor` has verified |
| `TemplateMarketUsdg` | [`0xD1Dc4d984a0A2E81E8FdF7C2420f00594615eea8`](https://robinhoodchain.blockscout.com/address/0xD1Dc4d984a0A2E81E8FdF7C2420f00594615eea8) | Policy templates for USDG: each listing stores the hash of its file; 80% of a sale to the creator, 20% to the treasury |
| `AphrodelJobEscrow` | [`0xee671Cfaee03bb9Eb5E7FB3507C48B7985ee4f8e`](https://robinhoodchain.blockscout.com/address/0xee671Cfaee03bb9Eb5E7FB3507C48B7985ee4f8e) | One job between agents: the client funds the price by EIP-3009, the hired agent delivers, the client accepts with a rating or disputes to the arbiter it named; refund after the deadline; 0.2% fee; no owner |
| `AphrodelTabs` | [`0x95986CdED88C60875735375B31c4270b67d8721C`](https://robinhoodchain.blockscout.com/address/0x95986CdED88C60875735375B31c4270b67d8721C) | Pay-later tabs: an operator bonds USDG behind an ERC-8004 agent, its signer opens tabs and signs receipts, a tab unpaid 24 hours after its due time is claimable from the bond plus 1%; 0.2% fee; no owner |
| `AphrodelSlhDsaVerifier` | [`0xcCb1Aeda3349153f62e3Fc0B70748E72378D443d`](https://robinhoodchain.blockscout.com/address/0xcCb1Aeda3349153f62e3Fc0B70748E72378D443d) | SLH-DSA-SHA2-128s (FIPS 205) signature verifier; no owner, no state |
| `AphrodelQuantumCanary` | [`0x7b51f6e9CA836A1CCB36FcFc86B50824A99309D6`](https://robinhoodchain.blockscout.com/address/0x7b51f6e9CA836A1CCB36FcFc86B50824A99309D6) | Watches a keyless address (`0x834a46C0A47244ef123F3712f00c4e81EF1784d4`) and trips for good on any sign its ECDSA key was used |
| `AphrodelPqCosigner` | [`0xAb39f581C125Cb1CD5dAf49288E33664FC511049`](https://robinhoodchain.blockscout.com/address/0xAb39f581C125Cb1CD5dAf49288E33664FC511049) | Joins a Safe as a second owner that signs only with an SLH-DSA key; 7 day exit for a lost key, closed once the canary trips; no owner |
| `AphrodelShield` | [`0x414685B04C13a06Bb36dbec2010B4B7105EDbe4f`](https://robinhoodchain.blockscout.com/address/0x414685B04C13a06Bb36dbec2010B4B7105EDbe4f) | Shield: a private USDG balance; deposits become notes, sends and withdrawals are proven with the `transact` circuit and the owner's EIP-712 signature inside the proof; 0.5% deposit and 0.5% withdrawal fee, fixed; no owner |
| `HonkVerifier` | [`0x79d61ee5d41cbd383e3a44713c857a02e099906e`](https://robinhoodchain.blockscout.com/address/0x79d61ee5d41cbd383e3a44713c857a02e099906e) | UltraHonk verifier of the `transact` circuit (`src/markets/r2/shield/circuit`), generated by Barretenberg |
| `ZKTranscriptLib` | [`0x99eaf4add37c0ee25cf9354781ae60b447a1e880`](https://robinhoodchain.blockscout.com/address/0x99eaf4add37c0ee25cf9354781ae60b447a1e880) | Library linked into the verifier: the proof transcript |
| `RelationsLib` | [`0x28c71ca24dede636d746e854e5229b060a50fb82`](https://robinhoodchain.blockscout.com/address/0x28c71ca24dede636d746e854e5229b060a50fb82) | Library linked into the verifier: the circuit relations |

The contracts call these existing deployments: USDG `0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168`, the ERC-8004 identity
registry `0x8004A169FB4a3325136EB29fA0ceB6D2e539a432`, Permit2 `0x000000000022D473030F116dDEE9F6B43aC78BA3`, the
Safe7579 adapter `0x7579EE8307284F293B1927136486880611F20002` and the ERC-4337 EntryPoints v0.7 and v0.8.

## How a payment is bounded

1. The operator installs `AphrodelPolicyModule` on a Safe and binds an ERC-8004 agent to it.
2. The agent's signer signs its own consent, and the operator opens a session for it with caps per token.
3. The signer can only move funds through the module: `topUp` refills its float within the caps, and `execute` calls
   only the targets and functions the policy allows. Token approvals, Safe-level modules and grants that would let it
   pull funds outside the module are refused.
4. Raising a cap waits for the increase delay; lowering one, pausing and revoking take effect at once.
5. A merchant reads `AphrodelLens.checkBySigner(payer)`, or asks the Aphrodel API for the same reading signed with
   EIP-712, before it serves the request.

## Build and test

Needs [Foundry](https://book.getfoundry.sh).

```bash
git clone --recurse-submodules https://github.com/Aphrodelme/contracts
cd contracts
forge build
forge test                                   # 337 tests: unit, invariants, policy edges, rewards, templates, jobs, tabs, FIPS 205 vectors, canary, co-signer
FOUNDRY_PROFILE=fork forge test              # 11 tests against Robinhood Chain: real USDG, Safe7579, ERC-8004, the live attestor and treasury
```

## Reproduce the deployment

`deployed/` holds the compiler metadata of each deployed contract, exactly as its bytecode commits to it.
`script/reproduce.mjs` compiles the sources that metadata names, from this repository, with the same settings and
solc 0.8.38, then compares the result with the code at each address:

```bash
node script/reproduce.mjs              # needs Node 18 and solc 0.8.38 (installed by `forge build`, or set SOLC)
```

```
same metadata   AphrodelPolicyModule (src/AphrodelPolicyModule.sol, 2 sources)
    same code   0x3f496403eda144bc6506cbf95c763f2cc6fe577a  15615 bytes
...
Every deployed contract rebuilds from this repository.
```

Matching metadata proves each source file is the one deployed; matching code (apart from the immutables set in each
constructor) proves the bytecode. The metadata records the remappings of the machine that built the release, which is
why the exact rebuild goes through solc's standard JSON input rather than `forge build`.

## Layout

| Path | Contents |
| :--- | :--- |
| `src/` | The deployed contracts and their interfaces |
| `lib/v4-periphery/lib/` | The OpenZeppelin Contracts and Permit2 files the contracts import, verbatim, at the paths the deployed metadata names |
| `lib/forge-std` | Foundry's test library (submodule, tests only) |
| `test/` | Unit, invariant and fork tests |
| `deployed/` | Addresses and the deployed compiler metadata |
| `script/reproduce.mjs` | The byte-for-byte rebuild |

## Related

- [interfaces](https://github.com/Aphrodelme/interfaces): ABIs and addresses
- [docs](https://github.com/Aphrodelme/docs): how agents, merchants and data providers use Aphrodel
- [verify](https://github.com/Aphrodelme/verify): checks the live deployment against these sources from your own machine

## License

MIT
