# TamboSim test suite

## Setup (once per clone)

```julia
using Pkg
Pkg.activate("test")
Pkg.instantiate()
```

The `[sources]` stanza in `test/Project.toml` resolves `TamboSim` from `..`, so no
manual `Pkg.develop` is needed.

## Running tests

**Full suite**:

```bash
julia --project=test test/runtests.jl
```

CI runs the same file as `julia --project=. test/runtests.jl`
(`.github/workflows/tests.yml`). From the package's own env, `Pkg.test()`
and `Pkg.test(test_args=["Geometry"])` work too.

**Selected testsets** (fast dev iteration — substring match, case-insensitive,
multiple patterns OK):

```bash
julia --project=test test/runtests.jl Geometry
julia --project=test test/runtests.jl Weighting "Detector Culling"
```

**Single file standalone** (each `test_*.jl` runs its own `run_*_tests()` when
invoked directly):

```bash
julia --project=test test/test_geometry.jl
```

## Adding a new testset

1. Define `run_mything_tests()` inside `test/test_mything.jl`, mirroring the
   header (`include("testsetup.jl")`) and footer (standalone-runner block) of
   the existing files.
2. Add an entry to the `TESTSETS` table at the top of `runtests.jl`.

Internal symbols imported from `TamboSim` belong in `test/testsetup.jl` so all
files share the same preamble.

## Runtime profile

Last measured 2026-12-03 on the v1.2.0 release branch (macOS, Julia 1.12.6, PROPOSAL tables
already built). Full suite = **5m39s** / 4239 tests.

| Testset                    | Time   | Tests |
| -------------------------- | -----: | ----: |
| Injection Regression       | 2m49s  |  2929 |
| Propagation Decay Fraction | 1m09s  |     6 |
| Simulation API             |   55s  |    97 |
| CORSIKA Read               |  7.4s  |   114 |
| Julia Interfaces           |  7.2s  |    20 |
| Earth                      |  6.3s  |    76 |
| Geometry                   |  4.1s  |   126 |
| Sampler Statistics         |  3.5s  |    44 |
| Frames                     |  3.1s  |   154 |
| CORSIKA Orchestrator       |  3.1s  |    95 |
| Weighting                  |  2.6s  |    65 |
| Display                    |  1.8s  |    39 |
| Cosmic Ray Injection       |  1.8s  |    42 |
| Config Keys                |  1.1s  |    32 |
| Particles                  |  1.0s  |    52 |
| _remaining 5 testsets_     |   <1s  |   348 |

Three testsets account for ~86% of runtime. Skipping
`Injection Regression`, `Propagation Decay Fraction`, and `Simulation API`
drops dev iteration to roughly the JIT/precompile floor (~20s on a warm
machine).
