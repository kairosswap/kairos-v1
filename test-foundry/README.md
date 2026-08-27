# Foundry Test Suite

This directory is the primary (audit-facing) test suite for the KairosSwap protocol.

**New to the protocol?** Start with [`AuditorIntro.t.sol`](./AuditorIntro.t.sol) — a 9-chapter
narrated walkthrough of the full lifecycle (deploy → LP supply → leveraged buySwap →
rate accrual → settlement → early exit → liquidation → escrow fallback), with comments
pointing at the highest-value areas to audit. Run it with full traces:

```shell
forge test --match-contract AuditorIntroTest -vvvv
```

## Layout

| Path | Contents |
|---|---|
| `*.t.sol` | Deterministic unit/integration suites (most extend `base/BaseTest.sol`) |
| `base/` | `BaseTest.sol` — shared fixture: Admin + SwapCore + mock oracles + 6-dec token + default market pair |
| `fuzz/` | Property fuzz tests (collateral, payments, share price, liquidation, utilization fee) |
| `invariants/` | Stateful invariant suites driven by `handlers/SwapHandler.sol` |
| `halmos/` | Symbolic proofs (see `halmos/README.md`); run via `pnpm halmos`, config in `../halmos.toml` |
| `stress/`, `Gas*.t.sol` | Gas grids and scale tests |
| `dev/` | Experimental rate-model oracles + JSON-fixture backtests (writes to `results/`) |

## Test-authoring footguns

Hard-won lessons; check this list before writing or debugging tests here.

- **via-IR caches `block.timestamp` across `vm.warp` inside a test function.** This project
  compiles with `via_ir = true`, and the optimizer may CSE/rematerialize a `block.timestamp`
  read taken *before* a `vm.warp`, so `vm.warp(block.timestamp + x)` can act on a stale value.
  Use absolute timestamps (anchor a `SETUP_TIME` constant in `setUp` and warp to
  `SETUP_TIME + offset`), and read time anchors back via external calls. See
  `RiskRateOracleCore.t.sol` for the pattern.

- **Halmos and `forge build` fight over the build cache.** Halmos runs its own `forge build`
  with AST output enabled; running a plain `forge build` in between invalidates those
  artifacts and halmos then fails with `KeyError: 'ast'` or "No tests". Two concurrent halmos
  runs race on the same cache. Fix: run halmos invocations sequentially, and if you hit the
  AST error, delete the stale `out/<File>.sol` directories and re-run.

- **The `markets()` / `swapPositions()` positional getters can't be fully destructured.**
  The 22-field `Market` tuple blows the stack even under via-IR ("Variable ... too deep").
  Use `staticcall` + `abi.decode` into a mirror struct (see `AuditorIntro.t.sol`), or
  destructure only the leading fields you need. Field *order* is load-bearing — never
  reorder the structs in `contracts/interfaces/Types.sol`.

- **E413: supply and withdraw can't happen in the same block.** Foundry executes a whole
  test in one block, so any test that supplies then withdraws needs
  `vm.roll(block.number + 1)` in between (Hardhat auto-mines per tx and never hits this).

- **BaseTest's `DEFAULT_LIQ_THRESHOLD` is actually the `leverageMultiplier` createMarket
  param.** There is no separate liquidation-threshold parameter; the name is historical.

- **BaseTest's default markets use the Cumulative rate convention**, so BUY_FIXED with a
  negative base rate reverts E512 there. Negative-rate tests need their own SpotCompound
  market pair (see `BuySwapCollateralCap.t.sol` for the recipe). Also, `MockOracle`
  auto-projects its cumulative index from its **last anchor** using the **current** rate:
  `setValue`/`_setOracleRate` does NOT re-anchor, so a rate change retroactively
  back-fills the entire window since the last anchor (only `setCumulativeIndex` resets
  it), and `_advanceTimeAndIndex` is just a warp. This is why the liquidation recipes
  warp first and *then* spike the rate — the spike lands on the whole elapsed window.

- **CI runs everything twice** (`forge test -vvv`, then `forge test --gas-report`), and
  fuzz/invariant prefixes multiply runs. Don't name a test `testFuzz_`/`invariant_` unless
  you mean it.
