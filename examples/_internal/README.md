# `examples/_internal/`

Maintenance scripts for the artifacts shipped with TamboSim. **Not curated
examples** — external users do not need anything here. For curated
user-facing examples, see [`../interactive/`](../interactive) and
[`../templates/`](../templates).

## Files

| File | What it does |
|---|---|
| [`make_example_output.jl`](make_example_output.jl) | Regenerate `../resources/example_output.jld2`, the small precomputed pipeline output that interactive walkthroughs 1, 2, 5 and 6 load. Re-run when the on-disk schema changes. |
| [`make_example_numu_output.jl`](make_example_numu_output.jl) | Regenerate `../resources/example_numu_output.jld2`, a small `MuonNeutrinoInjection` fixture that `test/test_run_corsika.jl` uses to check `plan_corsika_jobs` routing. Re-run when the on-disk schema or the geometry fixture changes. |
| [`rebuild_geometry_jld2.jl`](rebuild_geometry_jld2.jl) | Rebuild a tracked GCD-bundle JLD2 fixture (e.g. `colca_valley_3000.jld2`) from its HDF5 source. Re-run when JLD2's stored type names go stale (renames, struct-layout changes). |

## Conventions

- All three scripts compute `tambo_path` from `ENV["TAMBOSIM_PATH"]` (falling
  back to `dirname(dirname(@__DIR__))`) and activate the `examples/` env
  via `Pkg.activate(joinpath(@__DIR__, ".."))`, so they can be run
  directly with:
   
  ```bash
  julia path/to/script.jl
  ```
