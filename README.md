# kairos-protocol-bounty

KairosSwap — on-chain interest-rate swaps. Source snapshot for the Guardian program.

> **Generated, read-only source snapshot.** Produced from the KairosSwap protocol monorepo by an
> export script. `contracts/` holds the audit-scope Solidity (plus the interfaces/libraries it
> imports so it compiles); the Foundry suite + its mocks live under `test-foundry/` so the
> export is **runnable**. Do not open PRs here — changes land upstream and a fresh snapshot is regenerated.

## About KairosSwap

KairosSwap is a DeFi protocol for **on-chain interest-rate swaps** — trade interest-rate movements
with leverage, hedge interest-rate risk, or lock in a fixed yield. Each market pairs a fixed-rate
side against a floating-rate side that settles against a reference-rate index derived from a live
lending market (Aave / Compound / Morpho). An oracle stack (base-rate → risk-premium) feeds the
rates, while a bucketed pool tracks collateral, mark-to-market, and liquidations.

**Deeper dive:** full protocol documentation at [docs.kairosswap.com](https://docs.kairosswap.com).

## Documentation

Shipped with this snapshot (copied verbatim from the source repo, hash-pinned in
[`manifest.json`](./manifest.json) → `docFiles`):

- [`LICENSE`](./LICENSE) — Business Source License 1.1 — license terms for this source snapshot
- [`ARCHITECTURE.md`](./ARCHITECTURE.md) — Protocol architecture, money-movement flows, and an audit triage map
- [`contracts/CLAUDE.md`](./contracts/CLAUDE.md) — Authoritative architecture reference: file map, lifecycle, invariants & gotchas (agent-oriented)
- [`ERROR_CODES.md`](./ERROR_CODES.md) — Full error-code reference (E1xx config … E7xx validation)
- [`SCOPE_ASSUMPTIONS.md`](./SCOPE_ASSUMPTIONS.md) — Audit scope assumptions and known-accepted behaviors
- [`test-foundry/README.md`](./test-foundry/README.md) — Test-suite layout, auditor walkthrough entry point, test-authoring footguns

New to the protocol? Start with `ARCHITECTURE.md`, then run the executable walkthrough:
`forge test --match-contract AuditorIntroTest -vvvv` (`test-foundry/AuditorIntro.t.sol`).

## Previous audits

KairosSwap has undergone prior security reviews. The reports are published at
[docs.kairosswap.com/dev-docs/audit-reports](https://docs.kairosswap.com/dev-docs/audit-reports).

## Provenance

| | |
|---|---|
| Source commit | `4a24f62c47416ffd883799aac5143575ea12dfe3` |
| Generated at | `2026-12-09T17:50:15.195Z` |
| Audit-scope files (listed / pulled in to compile) | 48 / 0 |
| Test-support files (tests + mocks, **not** audit scope) | 296 |

Every **audit-scope** file (`contracts/`) is hash-pinned in [`manifest.json`](./manifest.json)
(`files[]`) and the table below — these are copied byte-for-byte, so their hashes pin back to the
source commit. The `gitBlobSha` is the standard Git blob SHA-1 — reproduce it to confirm a match:

```bash
git hash-object contracts/SwapCore.sol     # == manifest.json -> files[].gitBlobSha
sha256sum    contracts/SwapCore.sol         # == manifest.json -> files[].sha256
```

To verify the audit-scope files (and the shipped docs, which are also byte-for-byte copies) at
once, run [`./verify.sh`](./verify.sh) — it recomputes each SHA-256 and checks it against
[`manifest.sha256`](./manifest.sha256) (exit 0 = all match).

The test-support files (`test-foundry/`) are **not** hashed: mocks are relocated and tests have
their mock imports rewritten, so their bytes intentionally differ from the monorepo — a hash would
be a false provenance signal. They are listed by path under `manifest.json` → `testSupportFiles`.

`manifest.json.sourceRepoCommit` ties the whole set back to a single monorepo commit, so the
reviewed source is provably the source that gets deployed.

## Quick start

Self-contained — `forge-std` (forge-std v1.14.0) is vendored under `lib/`, so there is **no `forge
install` step**. Prerequisites: Node/npm and [Foundry](https://book.getfoundry.sh/getting-started/installation).
From a fresh clone:

```bash
npm run all        # one-shot: install deps → compile → run tests → verify hashes
```

…or run the steps individually. These npm scripts are defined in `package.json`:

| Script | What it runs |
|---|---|
| `npm run build`   | `npm install && forge build` — install deps, then compile contracts + tests |
| `npm run compile` | `forge build` — recompile (deps already installed) |
| `npm run test`    | `forge test` — unit + fuzz + invariant + stress suites |
| `npm run verify`  | `bash verify.sh` — recompute every audit-scope file's hash vs `manifest.sha256` |
| `npm run all`     | all of the above, from a clean checkout |

Compiler settings match the protocol exactly (solc 0.8.34, optimizer runs=200, viaIR, cancun).

CI runs the same checks on every push/PR to `main` — see
[`.github/workflows/ci.yml`](./.github/workflows/ci.yml) (verify hashes → `forge build` → `forge test`).

The **halmos** symbolic-execution suite (`test-foundry/halmos/`) is run with the separate `halmos`
tool, not `forge test` (its `check_`-prefixed functions are ignored by Foundry):

```bash
pip install halmos
halmos --match-contract Halmos
```

## Deployed addresses

To match source to on-chain bytecode. Core protocol contracts:

| Contract | base | mainnet |
|---|---|---|
| `Admin` | `0xa41704146AA45cb89D29aE2B317ee05D4d7bbB2C` | `0x270C1E07Bb33a57B2081012DeB9ba00b40268999` |
| `BucketBoundsLib` | `0x9A6D644261a742150883c351Cc9848c994d4BF95` | `0xaDf84a9d10baF48411CCb5d438f5C94e3058aA82` |
| `Errors` | `0x6bfB91bA3306270D56CF9659316D48c35Cf620C3` | `0x0b092CB0e4Db2213e0CE2F890a1089E9ac159914` |
| `OraclePokeLib` | — | `0xB749B4E7bD5AeC76686aBc3386215Db60C49826c` |
| `PoolInternalsLib` | `0x35c822803fC8c2C84d850e3122222F020701A519` | `0x477F317b49D88e884770746f711E8b311211d7c9` |
| `RateIndexLib` | `0xE9Aff1433B4C75d47f02b2FD2D5779De0B26A414` | `0x029905a3897aAA48871d4AF0CB9dc3a1a5837B8a` |
| `SwapCore` (= `SwapStore` proxy; SwapCore ABI at this address) | `0x43AA61834a0beBdC2023a0140aCFAb00A675EE90` | `0x8d271F5196Dd19E9C4A117ff8053285134582895` |
| `SwapCoreImpl` | `0xb43AAEd98E2a6287c6934af264749c79ce89FE67` | `0xB715849Ece023CFB9f02d2AD28dccA3778f0EDAD` |
| `SwapFormulas` | `0x8b93652Ff37d63e5Ee6B4c28EE9CB1D2aB04D3Aa` | `0x1E029f4F6bF5d881B391c72421b314Fec3A7E462` |
| `SwapPositionWrapper` | `0xdeD1FEE348C8793B46896F27A7D3B299FdA4a70D` | `0xF2FB84cC6cfB178EF4c9F559A1beaaD2A698457E` |
| `SwapStore` | `0x43AA61834a0beBdC2023a0140aCFAb00A675EE90` | `0x8d271F5196Dd19E9C4A117ff8053285134582895` |
| `SwapStoreGovernor` | `0x10Ac3b13c115CcEEB9D3dD28f7b31e662AaA3771` | `0x5eE50B1269158AdE85d3713B2fE9856c9C31Af1E` |
| `Utils` | `0x420370E7438A45D342b6c5D700a53cD56862aC41` | `0x9D005caeB09A22dfc6441ef021778017C73b467b` |
| `Views` | `0x233Df4536C38Bdc029ff54BfAC5F408A79dE95c4` | `0x63b3b36dFFf576aF5FCDA97C09ebDe21F8a1C976` |
| `VirtualShareLib` | `0x561e285B9069e5f961Df125bF44eB011D6E3AF27` | `0xB05CBb80C73Db8e01311A22b48Ed3E37B9D6DD1F` |

### Oracle stacks

The oracle stack is deployed as per-market named instances. Live stacks:

#### Aave v3 USDC — live oracle stack (borrow)

Reference rate → base swap rate → risk premium, as wired for the Aave USDC markets.

| Role | Contract | base | mainnet |
|---|---|---|---|
| Reference rate (cumulative Aave borrow index) | `CumulativeIndexBorrowAave` | `0xDF0812F3A05f9E43688e8Bc31ADd2E7b672ce19B` | `0x2beE013B25413353a35Cc8Eb1B642660724BF380` |
| Base rate | `IndexBaseRateV1` | `0xE62ef67bBA882017Ff7427AC0Bb6755E1B9DB818` | `0x0340af51A60d81B5cD9C340B7d565f441d30F184` |
| Base rate floor | `AaveBaseBorrowRateMinimum` | `0x5BeC6e50c4984e90B781d64b92e9EAf9193baE17` | `0x04F0081bBb404D5A7B235a456Bb25C7c1B5F9B30` |
| Base swap rate — fixed side (upgradable wrapper) | `UpgradableTenorRateOracle` | `0x40dC9A3CDc382945601750092C1CD796b51F31d5` | `0xA02eF38209FDd5AcC6e1e2A35eeEC7FeC98b9a06` |
| Base swap rate — floating side (raw twin) | `RawIndexBaseRateV1` | `0xdf0dcbfF098Be167ad6691BFC32445f5cE85E407` | `0x0BCC0187a1B9276286A776eC9f5748Fad7fdC92A` |
| Base swap rate — floating side (upgradable wrapper) | `UpgradableTenorRateOracle` | `0xCe512E2231c9644ba21a31F288aee1E3Ad245613` | `0xF6dB5506cD9Bbc8A6a43ff5556FC9BE3B8e00642` |
| Risk premium (signed) | `RiskRateOracle` | `0x345Bb29e5031e3097459102b32c458a865cD6B20` | `0x9D2AB2720A374399AE922AFfBc075f6d0ceAB945` |
| Risk-premium wrapper — upper (1d) | `UpgradableSidedPremiumOracle` | `0xf950E551B489e6187ff07520FDfe796E72383D1d` | `0x61d879FEc107b82455e87fc3d731a70afc679c88` |
| Risk-premium wrapper — lower (1d) | `UpgradableSidedPremiumOracle` | `0xaC3b8c8E2D32311B8A6C6Ba2d95C17Eb95f1E81A` | `0x78182088202453EbBe942432F968Cdc7055451B6` |

## Files

The **`contracts/` tree is 100% audit scope.** The table below lists it: `source` is `listed`
(explicitly exported) or `dependency` (pulled in so the project compiles).

The runnable test suite lives under **`test-foundry/`**, and the mocks it needs under
**`test-foundry/mocks/`** (relocated out of `contracts/` so the audited tree stays pure). All of it
ships as `test-support` — out of audit scope and **not** hash-pinned (it's rewritten, so it differs
from source by design); it's listed by path in [`manifest.json`](./manifest.json) → `testSupportFiles`.

| File | Source | nSLOC | gitBlobSha | sha256 |
|---|---|---|---|---|
| `contracts/Admin.sol` | listed | 277 | `3cb66f40666377e912c5aca743499771664646f5` | `8e97ec03053c9ce5…` |
| `contracts/SwapCore.sol` | listed | 868 | `2ebf8dabb1576eb328e75f76f66d5fa63cf076a7` | `734cedd63ba9c0b3…` |
| `contracts/SwapPositionWrapper.sol` | listed | 259 | `c909cba3c0322303cec6dbcd2dbf0685b5868b21` | `037c7dfd6caa75ad…` |
| `contracts/SwapStore.sol` | listed | 23 | `ecd7ce505d119e99bda4324e50adf453c3339768` | `b9dedb04160d330b…` |
| `contracts/SwapStoreGovernor.sol` | listed | 181 | `513baeebacaf0a4ae1849bbc4590620548cb626f` | `bdcd2636333da7bf…` |
| `contracts/interfaces/External.sol` | listed | 38 | `f4ca83d554a9c599ace628160f74ba0ab402cca1` | `b5fed088da2bf15c…` |
| `contracts/interfaces/ISwapCore.sol` | listed | 129 | `176d60f7a5bdb8631cd2a49c03a8b0233eb77378` | `a6aa50e0f2131d29…` |
| `contracts/interfaces/ISwapPositionWrapper.sol` | listed | 44 | `ba951c771067fe971809469f513a2b4f097fab18` | `99b991e0a07a62b1…` |
| `contracts/interfaces/Types.sol` | listed | 153 | `4841a8a2433662af22155fa2c6eb6753c1601a8d` | `d37fc155b8ee4425…` |
| `contracts/lib/BucketBoundsLib.sol` | listed | 579 | `041f64c99b536b77875b3a238e210fd0995cb9c6` | `af70656365aaceaf…` |
| `contracts/lib/Errors.sol` | listed | 94 | `99f445017f2269b8559db84909fd6920e887de88` | `d133766557f1e463…` |
| `contracts/lib/OraclePokeLib.sol` | listed | 75 | `50d8f018732057e03b83dcf16a1e4dbae5d1d34e` | `3cb9fd052efa41da…` |
| `contracts/lib/PoolInternalsLib.sol` | listed | 404 | `9326557e6c956b798f5931a6da18b1fb8f860e90` | `06926ac2744529de…` |
| `contracts/lib/RateIndexLib.sol` | listed | 272 | `473b9d1567fb1082d7bfa6d9ebec5ec0b5f784fb` | `38d64b3d728dda2d…` |
| `contracts/lib/SwapEvents.sol` | listed | 156 | `878406e662778dd0b2f92312ff52f6b85215b585` | `9945e57c8ae978bb…` |
| `contracts/lib/SwapFormulas.sol` | listed | 1450 | `cba33472ed9a0fec380a6cbb2291fcbe76539226` | `297e644c30cbbed3…` |
| `contracts/lib/Utils.sol` | listed | 1365 | `903ff713ad7c0ec5126151e452a88af919054ce0` | `9cba33b27d3218fa…` |
| `contracts/lib/Views.sol` | listed | 853 | `f24329060ffa70e720f52109250c99e8f420baa8` | `051144f8f2f50603…` |
| `contracts/lib/VirtualShareLib.sol` | listed | 783 | `93e282fbcc471118a9b1922e0110ba9f1b95f221` | `5a3abc1edf6a0d42…` |
| `contracts/oracles/BaseRateAverageIndex/AaveBaseBorrowRateMinimum.sol` | listed | 48 | `f27563a78e23de4c46722262e0e5ac86669eec38` | `64f8c8fb0024d681…` |
| `contracts/oracles/BaseRateAverageIndex/IBaseRateMinimum.sol` | listed | 4 | `b242cc399c3ad28697ffda86772ca11c3654bce8` | `5401929740ab59ea…` |
| `contracts/oracles/BaseRateAverageIndex/IndexBaseRateV1.sol` | listed | 288 | `35bca898c9d942ae40bb48b126479f966b48b288` | `226e40da13086082…` |
| `contracts/oracles/BaseTimelockedOracle.sol` | listed | 696 | `6a7d648bed814c60fd4256faf394601983fd5f3d` | `509bcfa0770e6fa0…` |
| `contracts/oracles/RiskRateOracle.sol` | listed | 156 | `d2d6664c614074be01513433ab1a6dd80a1cf910` | `89fa0f3850c16908…` |
| `contracts/oracles/adapters/ChainlinkAdapterV0.sol` | listed | 88 | `12aa48a594d9d5c163cf6d056a00964f84b7e31d` | `2ee1df1a2df3de3a…` |
| `contracts/oracles/adapters/PythAdapter.sol` | listed | 88 | `422d22db8571b571bf89498a3efe4d00066bedae` | `9062eebf9943a4e2…` |
| `contracts/oracles/cumulativeIndex/AbstractCumulativeIndex.sol` | listed | 23 | `e38ce4c782c3388d95f12f12792432a946a49679` | `cb2fc5a428392594…` |
| `contracts/oracles/cumulativeIndex/CumulativeIndexBorrowAave.sol` | listed | 67 | `b4450f1718cb8583032fb0064da7bdb45fa7667a` | `a0a7ac1672e19ba3…` |
| `contracts/oracles/wrappers/BaseUpgradableOracleWrapper.sol` | listed | 196 | `e5a618c786a7d167b3a7435628d61af14040a0fd` | `1a270623aab2c81e…` |
| `contracts/oracles/wrappers/UpgradableRateOracle.sol` | listed | 37 | `8317536955e56aa9a9531ccc11ba13f76d7d4f6a` | `406bcd92bd9ca63a…` |
| `contracts/oracles/wrappers/UpgradableSidedPremiumOracle.sol` | listed | 62 | `263878c133c45b5c277cb538852a901d22606cb9` | `8cbfdbac4dbff41c…` |
| `contracts/oracles/wrappers/UpgradableTenorRateOracle.sol` | listed | 163 | `0f275c39b751d54cb0b875dd0fb6eda8cc0cfea9` | `1c9933f5b44033e9…` |
| `contracts/v1.1/adapters/KairosBuyerAdapter.sol` | listed | 346 | `2a4e61aa1387549f7871ec00802e95df35f3aba5` | `219a2fa5d284a94a…` |
| `contracts/v1.1/adapters/KairosBuyerAdapterFactory.sol` | listed | 65 | `b75901919702cf59da57f02a439bb13bc3ff3f55` | `3a8e9d75c4d9d457…` |
| `contracts/v1.1/adapters/KairosMarketAdapter.sol` | listed | 200 | `52ab1d97e92d664fbbd54cddf0862e7613396788` | `eca2029824eff17e…` |
| `contracts/v1.1/adapters/KairosMarketAdapterFactory.sol` | listed | 58 | `56d4b1854b32911bd6f0b6f825bd9bf4cb9fff8b` | `a9723b7a306fe321…` |
| `contracts/v1.1/interfaces/morpho/IAdapter.sol` | listed | 16 | `7b75ca6e84b7ff595989f5af877cd0108c5cc0fc` | `5ba0caf1de59ca7f…` |
| `contracts/v1.1/interfaces/morpho/IVaultV2.sol` | listed | 33 | `4906fdc6d873350909a04d70398ea0a91bb2de29` | `cb7537f1971f9e38…` |
| `contracts/v1.1/oracles/BaseRateAverageIndex/MorphoBaseRateV1.sol` | listed | 414 | `456600a543608158caa8fa6f15c39938a28a7be3` | `161648fb0e116681…` |
| `contracts/v1.1/oracles/BaseRateAverageIndex/MorphoSupplyBaseRateV1.sol` | listed | 71 | `935647364bc4b1b5505d83e62fe0ce35623d988b` | `834da78a114e50ca…` |
| `contracts/v1.1/oracles/BaseRateAverageIndex/RawMorphoBaseRateV1.sol` | listed | 49 | `5a21acb64c76a77fd3eea3681342dfbd2bafff20` | `dd6a5270bfc4f22d…` |
| `contracts/v1.1/oracles/cumulativeIndex/AbstractCumulativeIndexMorpho.sol` | listed | 60 | `0adb5a631761a20d397a74624c65c7df15f1abd4` | `feedb77470bb5601…` |
| `contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexBorrowCompound.sol` | listed | 67 | `41475daa490dde73bad05db1c55b013b2956ed48` | `c7e9932f8cd571a3…` |
| `contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexBorrowMorpho.sol` | listed | 47 | `1b2b602a20c1056c34081199755b33c81c8d6b85` | `2db689d63714a179…` |
| `contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexSupplyAave.sol` | listed | 50 | `c79b44bf6ec3c426a0c4cb6a819a39a337e0be05` | `264c49840b6b3a86…` |
| `contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexSupplyCompound.sol` | listed | 67 | `5d0429b4ac8fab2c64c3a79cd3561a075d11749b` | `42b2c844dce9b0a5…` |
| `contracts/v1.1/oracles/cumulativeIndex/CumulativeIndexSupplyMorpho.sol` | listed | 102 | `42d69681786dfe7c03e9e7b5fc19b498cba8006f` | `03cb9e6cd15a567d…` |
| `contracts/v1.1/oracles/cumulativeIndex/IMorphoSupplyIndexSource.sol` | listed | 5 | `0e22ea0f05adc532fa8366ee9003eabb64106e83` | `5dcead21e3d2cc19…` |
