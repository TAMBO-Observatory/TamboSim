# TamboSim resources

Static input data the package needs at runtime — geometry meshes,
cross-section tables, configuration examples, and the PROPOSAL energy-
loss tables. Most of these are committed to the repo; the only
exception is `proposal_tables/`, which is generated on first use and
gitignored.

## Layout

```
resources/
├── configuration_examples/     example TOML configs
├── geometry/                   site geometries (HDF5 + JLD2)
├── sites/                      atmosphere + geomagnetic field per site (TOML)
└── proposal_tables/            PROPOSAL energy-loss tables (gitignored)
```

## `configuration_examples/`

Hand-edited TOML files that drive the four pipeline stages
(`[injection]`, `[proposal]`, `[corsika]`, plus `[geometry]` for the
input bundle). Every other example or template that takes a `--config`
argument defaults to one of these.

A key TamboSim does not read gets a warning, and is then ignored: each
stage warns about unknown keys in its own table (in `[injection]`, a key
only another `strategy` reads counts as unknown), and
`TamboSim.check_config(config)`, which the templates call after loading a
file, also warns about unknown top-level tables and `[geometry]` keys.
From TamboSim 2.0 these will be errors. The accepted keys are
`INJECTION_CONFIG_KEYS`, `PROPOSAL_CONFIG_KEYS`, `CORSIKA_CONFIG_KEYS` and
`GEOMETRY_CONFIG_KEYS` in the source.

| File | Purpose |
|---|---|
| `tau_neutrino_cc.toml` | The standard nu_tau CC configuration for the Colca Valley site, used for the TAMBO sensitivity paper. |
| `muon_neutrino_cc.toml` | Muon-neutrino CC variant; sets `strategy = "MuonNeutrinoInjection"`, and the injected muon goes straight to CORSIKA with no PROPOSAL decay step. |
| `cosmic_ray_proton.toml` | Cosmic-ray proton injection variant; sets `strategy = "CosmicRayInjection"` so `inject!` dispatches to the proton backend. Pass to `templates/3_inject.jl` via `--config`. |
| `atmospheric_muon.toml` | Atmospheric-muon variant; injects muons (`pdg = 13`) through `strategy = "CosmicRayInjection"` at a 6.5 km injection altitude, for weighting against an altitude-dependent muon flux such as TamboAtmMuonFlux.jl. |

The two neutrino configs' CORSIKA energy cuts (`hadron_ecut` = `mu_ecut`
= 0.05 GeV, `em_ecut` = 0.001 GeV; photons are cut at `em_ecut` too
unless an optional `gamma_ecut` is set) produce more complete shower
particle lists at higher computational cost. For fast test runs, raising
every CORSIKA `*_ecut` to ~1 GeV, as the cosmic-ray and atmospheric-muon
configs do, cuts shower-generation time substantially at the price of
fewer low-energy particles.

Path entries inside these configs use placeholders that
`TamboSim.relativize!(config)` substitutes at load time:

- `_TAMBOSIM_PATH_` — the TamboSim package root.
- `_TAMBO_DATA_PATH_`, `_TAMBO_CORSIKA_PATH_`, `_TAMBO_FLUPRO_PATH_` —
  values of the corresponding `TAMBO_DATA_PATH` / `TAMBO_CORSIKA_PATH` /
  `TAMBO_FLUPRO_PATH` environment variables, used by OSG production
  configs to defer cluster-specific paths to runtime.

`relativize!` also resolves bare relative paths against the package
root.

## `geometry/`

Self-contained site geometries. The main format consumed by the pipeline is `.jld2`, a G/C/D frame bundle (geometry, detector configuration, detector layout). The `.h5` file is the full precision source for this file. 

The CORSIKA executable `tambo_shower` requires PLY meshes for the terrain and observation surface; these are generated on demand by the CORSIKA input stage from the JLD2 bundle.

| File | Format | Consumer |
|---|---|---|
| `<site>.h5` | HDF5 | `build_gcd_bundle` (full-precision source) |
| `<site>_<resolution>.jld2` | JLD2 | TamboSim runtime (loaded directly via `load_frames`) |

The currently-shipped site is **Colca Valley**:
- `colca_valley.h5` — HDF5 source. Multiple resolutions are stored as
  named groups. Both are closed whole-Earth triangulations from Kiara
  Carloni's base triangulations: the suffix N is the number of mesh
  points in each of three zones around the site (roughly < 10 km,
  10–50 km and the rest of the globe), so a group has 3N vertices and
  6N − 4 triangles. `colca_valley_30000` (90 000 vertices, 179 996
  triangles, 2161 detector faces) is the production mesh;
  `colca_valley_3000` (9 000 vertices, 17 996 triangles, 177 detector
  faces, ≈ 340 m triangles near the site) is the coarse one. Both
  detector regions cover the same ≈ 12.8 km².
- `colca_valley_3000.jld2` — pre-built test GCD bundle from the
  `colca_valley_3000` group. Every shipped config's `[geometry]
  geometry_path` points at it, so templates 3–6 use it unless given
  `--geometry`. Its surface is closed, so `corsika_run!` can hand it to
  CORSIKA as the terrain mesh, cropped (`max_radius_km`) or not.

To generate a new site, see [`examples/templates/1_create_geometry.jl`](../examples/templates/1_create_geometry.jl).

## `sites/`

One TOML file per observation site, giving the atmosphere layer profile and
the local geomagnetic field — the two location-dependent inputs to CORSIKA.
`[corsika] site_file` gives the path to one of these, or to a file of your own;
`tambo_shower` reads it via `--site-file`, so **adding or editing a site needs
no rebuild**. Any number of layers is supported.

| File | Purpose |
|---|---|
| `colca.toml` | TAMBO site, Colca Valley. Local radiosonde / reanalysis fit. |
| `lima.toml` | TAMBO-4 Lima validation site. ERA5 garua-season fit. |

The schema, unit conventions and the "how to add a site" notes are in
[`sites/README.md`](sites/README.md).

## `proposal_tables/`

PROPOSAL caches its interpolated energy-loss tables here on first use.
Roughly 1 200 small files; can run into the hundreds of megabytes once
fully populated. Gitignored (`*.json` and `*.dat` patterns) — first run
on a fresh checkout takes several minutes while these get written, and
subsequent runs reuse them. Safe to delete if the directory grows
unwieldy; PROPOSAL will rebuild what it needs.

The two neutrino configs point `[proposal] tablespath` here. Without the
key, the tables go to `$TAMBO_DATA_PATH/proposal_tables` (or under
`tempdir()` when `TAMBO_DATA_PATH` is unset).
