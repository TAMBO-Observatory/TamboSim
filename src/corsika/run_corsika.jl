
"""
    CORSIKA_CONFIG_KEYS

Every key the `[corsika]` table may hold. [`check_corsika_config`](@ref)
warns about any other key, so a misspelt or retired key is reported instead of
being silently ignored. The key is still stamped on the M frame with the rest of
the config, as a record of what was given. A new key that [`corsika_run!`](@ref) or [`build_corsika_argv`](@ref) reads
must be added here.
"""
const CORSIKA_CONFIG_KEYS = (
    # Required.
    "corsika_path", "site_file", "em_ecut", "mu_ecut", "hadron_ecut",
    # Optional, read by corsika_run! and build_corsika_argv.
    "seed", "gamma_ecut", "pi0_ecut", "hadron_model", "thinning", "nevent",
    "force_overwrite", "time_command",
    "use_terrain_mesh", "max_radius_km", "watertight_depth_km",
    "executor", "executor_sbatch_prefix", "executor_dump_path",
    # FLUKA's environment for tambo_shower. Not read here: the caller exports
    # them before the binary runs (TamboSimProd's 2_plan_showers.jl).
    "FLUPRO", "FLUFOR",
)

"""
    check_corsika_config(config::AbstractDict) -> nothing

Warn about every key of the `[corsika]` table `config` that is not in
[`CORSIKA_CONFIG_KEYS`](@ref); those keys are ignored, and become an error in
TamboSim 2.0. [`corsika_run!`](@ref) calls it before doing anything else, and
[`build_corsika_argv`](@ref) calls it too, for callers that build argv
directly (each set of unrecognized keys warns once per session, not per job).
"""
check_corsika_config(config::AbstractDict) =
    _check_config_keys("[corsika]", config, CORSIKA_CONFIG_KEYS)

"""
    _gamma_ecut(config::AbstractDict) -> Union{Nothing, Unitful.Energy}

The optional photon cut `[corsika] gamma_ecut`, given in GeV like the other
cuts, as a `Quantity`; `nothing` when the key is absent. Errors unless it is a
positive, finite number (`true` is not one).
"""
function _gamma_ecut(config::AbstractDict)
    haskey(config, "gamma_ecut") || return nothing
    x = config["gamma_ecut"]
    (x isa Real && !(x isa Bool) && isfinite(x) && x > 0) || error(
        "[corsika] gamma_ecut must be a positive number (GeV), got $(repr(x))")
    return Float64(x) * u"GeV"
end

"""
    _pi0_ecut(config::AbstractDict) -> Union{Nothing, Unitful.Energy}

The optional π⁰ cut `[corsika] pi0_ecut`, given in GeV like the other cuts, as
a `Quantity`; `nothing` when the key is absent. Errors unless it is a finite
number of at least 1e-6 GeV (`true` is not one), the binary's floor: that value
lets every π⁰ decay except those at rest, whose zero-length step gives NaN.
"""
function _pi0_ecut(config::AbstractDict)
    haskey(config, "pi0_ecut") || return nothing
    x = config["pi0_ecut"]
    (x isa Real && !(x isa Bool) && isfinite(x) && x >= 1e-6) || error(
        "[corsika] pi0_ecut must be a number of at least 1e-6 (GeV), got $(repr(x))")
    return Float64(x) * u"GeV"
end

"""
    site_file_path(config::Dict) -> String

Path to the site file named by `[corsika] site_file`, checked for existence.

A site file bundles the atmosphere layer profile with the geomagnetic field and
is passed to `tambo_shower` as `--site-file`; the schema, and the files shipped
in `resources/sites/`, are documented in `resources/sites/README.md`.

The value is a path. A relative path is resolved against the package root, so
`"resources/sites/colca.toml"` works; an absolute path is used as given.

The relative-path handling is deliberately done here rather than relying on
[`relativize!`](@ref): not every consumer runs it (`test/corsika_binary/1_plan.jl`
reads its configs with a bare `TOML.parsefile`), and a path the binary must open
should not depend on which loader the caller happened to use. Resolving an
already-absolute path is a no-op, so this composes with `relativize!` rather
than fighting it.
"""
function site_file_path(config::Dict)
    path = get(config, "site_file", nothing)
    isnothing(path) && error(
        "[corsika] requires a `site_file` key: the path to a site TOML supplying " *
        "the atmosphere layer profile and the geomagnetic field. TamboSim ships " *
        "resources/sites/colca.toml and resources/sites/lima.toml; see " *
        "resources/sites/README.md for the schema.")
    resolved = isabspath(path) ? String(path) :
               joinpath(get_tambosim_path(), path)
    isfile(resolved) || error("[corsika] site_file not found: $(resolved)")
    return resolved
end

"""
    _make_job(particle, event_id, decay_id, base_seed, detector_bvh, base_outdir)

Build a single CORSIKA job record. Returns `nothing` if `particle`'s
trajectory does not intersect `detector_bvh`. Internal helper for
[`plan_corsika_jobs`](@ref).
"""
function _make_job(particle, event_id, decay_id, base_seed, detector_bvh, base_outdir)
    ray = Ray(particle)
    isect = find_intersect(ray, detector_bvh)
    isnothing(isect) && return nothing
    seed = Int(abs(hash((base_seed, event_id, decay_id))) % typemax(Int32))
    outdir = joinpath(base_outdir,
                      "event_$(lpad(event_id, 6, '0'))",
                      "shower_$(decay_id)")
    return (; event_id, decay_id, primary=particle, intercept=isect.point, seed, outdir)
end

"""
    plan_corsika_jobs(frames::TamboFrames, config::Dict, base_outdir::String)
        -> Vector{NamedTuple}

Strategy-dispatched job enumeration for CORSIKA. Returns one NamedTuple
per shower to dispatch, with fields
`(event_id, decay_id, primary, intercept, seed, outdir)`. `outdir` is the
absolute path `<base_outdir>/event_<padded>/shower_<idx>/`.

Branches on the latest M frame's `m["injection"]["strategy"]`:

- `"NeutrinoInjection"`: one job per non-neutrino (`pdg ∉ {12,14,16}`)
  particle in `q["proposal_decay_products"]`.
- `"MuonNeutrinoInjection"`: one job per `q["injection_final_state"]`
  muon (the CC-vertex muon), with `decay_id = 1`. CORSIKA transports
  the muon through rock→air and generates in-air radiative sub-showers.
- `"CosmicRayInjection"`: one job per `q["injection_initial_state"]`
  (the arriving primary), with `decay_id = 1`.

Jobs whose primary trajectory does not intersect the detector region are
dropped. Seeds are derived deterministically from
`hash((config["seed"], event_id, decay_id))`, so re-running
`plan_corsika_jobs` on the same inputs yields identical jobs with identical
seeds.

Reads `detector_bvh` from the D frame attached to the latest M frame.
"""
function plan_corsika_jobs(frames::TamboFrames, config::Dict, base_outdir::String)

    m_frame = _get_last_frame(frames, 'M')
    d_frame = m_frame.d_frame
    detector_bvh = d_frame["detector_bvh"]

    strategy = m_frame["injection"]["strategy"]
    base_seed = config["seed"]

    jobs = NamedTuple[]
    for frame in frames.q_frames
        event_id = frame["event_id"]

        if strategy == "NeutrinoInjection"
            haskey(frame, "proposal_decay_products") || continue
            for (idx, particle) in enumerate(frame["proposal_decay_products"])
                abs(Int(particle.pdg)) in (12, 14, 16) && continue
                job = _make_job(particle, event_id, idx, base_seed,
                                detector_bvh, base_outdir)
                isnothing(job) && continue
                push!(jobs, job)
            end

        elseif strategy == "CosmicRayInjection"
            haskey(frame, "injection_initial_state") || continue
            job = _make_job(frame["injection_initial_state"], event_id, 1,
                            base_seed, detector_bvh, base_outdir)
            isnothing(job) && continue
            push!(jobs, job)

        elseif strategy == "MuonNeutrinoInjection"
            haskey(frame, "injection_final_state") || continue
            job = _make_job(frame["injection_final_state"], event_id, 1,
                            base_seed, detector_bvh, base_outdir)
            isnothing(job) && continue
            push!(jobs, job)

        else
            error("plan_corsika_jobs: unknown injection strategy $(strategy)")
        end
    end
    return jobs
end

"""
    build_corsika_argv(job, mesh_paths, ecuts, config) -> Vector{String}

Build the argv vector for one invocation of `tambo_shower`. 

# Arguments
- `job::NamedTuple`: one element from [`plan_corsika_jobs`](@ref). Uses
  `job.primary`, `job.intercept`, `job.seed`, `job.outdir`.
- `mesh_paths::NamedTuple`: `(obs, terrain)`; `terrain` may be `""` to
  disable the terrain mesh.
- `ecuts`: 3-tuple `(emcut, mucut, hadcut)` of `Quantity` energies.
- `config::Dict`: `[corsika]` TOML table. Consults `"corsika_path"`,
  `"site_file"` (**required**, no default; path to a site TOML -- see
  [`site_file_path`](@ref) -- which supplies the atmosphere layer profile
  and the geomagnetic field),
  `"gamma_ecut"` (default unset; a kinetic-energy cut in GeV for photons
  only, passed as `--gammacut`; unset, `tambo_shower` cuts photons at
  `em_ecut` like electrons and positrons),
  `"pi0_ecut"` (default unset; a kinetic-energy cut in GeV for π⁰ only,
  at least 1e-6, passed as `--pi0cut`; unset, `tambo_shower` cuts π⁰ at
  `hadron_ecut` like other hadrons, which drops a π⁰ below it before it
  decays),
  `"hadron_model"` (default `"SIBYLL-2.3d"`), `"thinning"` (default
  `1e-6`), `"nevent"` (default `1`), `"force_overwrite"` (default
  `false`; passes `--force` to the binary), `"time_command"` (default
  unset; when set to e.g. `["/usr/bin/time", "-v"]` it is prepended to
  argv so each `tambo_shower` call is wrapped by that timing command).
  Any key not in [`CORSIKA_CONFIG_KEYS`](@ref) is ignored with a warning.
"""
function build_corsika_argv(job::NamedTuple, mesh_paths::NamedTuple, ecuts, config::Dict)
    check_corsika_config(config)
    primary = job.primary
    inject_ecef    = convert(ecefcoordinates, primary.position)
    intercept_ecef = convert(ecefcoordinates, job.intercept)
    injectX    = ustrip(u"m", inject_ecef.point[1])
    injectY    = ustrip(u"m", inject_ecef.point[2])
    injectZ    = ustrip(u"m", inject_ecef.point[3])
    interceptX = ustrip(u"m", intercept_ecef.point[1])
    interceptY = ustrip(u"m", intercept_ecef.point[2])
    interceptZ = ustrip(u"m", intercept_ecef.point[3])

    emcut, mucut, hadcut = ustrip.(collect(ecuts) .|> u"GeV")
    taucut = mucut  # no separate tau cut in config; default to muon cut

    site_file = site_file_path(config)

    hadron_model    = get(config, "hadron_model", "SIBYLL-2.3d")
    thinning        = get(config, "thinning", 1e-6)
    nevent          = get(config, "nevent", 1)
    force_overwrite = get(config, "force_overwrite", false)

    argv = [
        config["corsika_path"],
        "--pdg",         string(Int(primary.pdg)),
        "--energy",      string(ustrip(primary.energy |> u"GeV")),
        "--inject-x",    string(injectX),
        "--inject-y",    string(injectY),
        "--inject-z",    string(injectZ),
        "--intercept-x", string(interceptX),
        "--intercept-y", string(interceptY),
        "--intercept-z", string(interceptZ),
        "--obs-mesh",    mesh_paths.obs,
        "--site-file",   site_file,
        "--emcut",       string(emcut),
        "--hadcut",      string(hadcut),
        "--mucut",       string(mucut),
        "--taucut",      string(taucut),
        "-M",            hadron_model,
        "-N",            string(nevent),
        "--seed",        string(job.seed),
        "--emthin",      string(thinning),
        "-f",            job.outdir,
    ]
    gamma_ecut = _gamma_ecut(config)
    isnothing(gamma_ecut) ||
        append!(argv, ["--gammacut", string(ustrip(u"GeV", gamma_ecut))])
    pi0_ecut = _pi0_ecut(config)
    isnothing(pi0_ecut) ||
        append!(argv, ["--pi0cut", string(ustrip(u"GeV", pi0_ecut))])
    if !isempty(mesh_paths.terrain)
        append!(argv, ["--terrain-mesh", mesh_paths.terrain])
    end
    force_overwrite && push!(argv, "--force")
    time_command = string.(get(config, "time_command", String[]))
    isempty(time_command) || (argv = vcat(time_command, argv))
    return argv
end

# =============================================================================
# Built-in executors
# =============================================================================

"""
    run_local(argv, job)

Default [`corsika_run!`](@ref) executor: ensures `job.outdir` exists
(removing any prior contents) and runs `Cmd(argv)` synchronously.
"""
function run_local(argv, job)
    if isdir(job.outdir)
        rm(job.outdir, recursive=true)
    end
    mkpath(job.outdir)
    run(Cmd(argv))
end

"""
    run_sbatch(prefix::String) -> executor

Return a [`corsika_run!`](@ref) executor that submits each job via
`sbatch <prefix split on whitespace> --wrap="<argv shell-escaped and joined>"`.
`prefix` carries sbatch options as a single whitespace-separated string;
it is split locally because Julia backticks don't shell-split interpolated
strings. The job command is passed through `--wrap` so sbatch executes it
inline rather than treating it as a script path.
"""
function run_sbatch(prefix::String)
    prefix_args = split(prefix)
    return (argv, _job) -> run(`sbatch $prefix_args --wrap=$(join(Base.shell_escape.(argv), " "))`)
end

"""
    dump_to_file(io::IO) -> executor

Return a [`corsika_run!`](@ref) executor that writes one JSONL record per
job to `io`. Each line is a JSON object with keys `event_id`, `decay_id`,
`outdir`, and `argv` (the full argv vector). Does not create directories
or run anything; consumable by Snakemake / OSG / `jq` / bash.
"""
function dump_to_file(io::IO)
    return function (argv, job)
        record = (event_id=job.event_id,
                  decay_id=job.decay_id,
                  outdir=job.outdir,
                  argv=argv)
        JSON3.write(io, record)
        write(io, '\n')
    end
end

"""
    collect_jobs(records::Vector) -> executor

Return a [`corsika_run!`](@ref) executor that pushes `(; job, argv)`
NamedTuples into `records` and does nothing else. Intended for the
"collect → filter → dispatch yourself" workflow:

```julia
records = []
corsika_run!(frames, config, base_outdir; executor=collect_jobs(records))
records = filter(r -> r.job.primary.energy > 1u"PeV", records)
for r in records
    run(Cmd(r.argv))   # or sbatch, or anything else
end
```
"""
function collect_jobs(records::Vector)
    return (argv, job) -> push!(records, (; job, argv))
end

"""
    _run_jobs(jobs, mesh_paths, ecuts, config, executor)

Internal dispatch loop. For each job in `jobs`, build the argv vector and
hand `(argv, job)` to `executor`. Failures in `executor` are caught and
logged, not propagated.
"""
function _run_jobs(jobs, mesh_paths, ecuts, config, executor)
    for job in jobs
        argv = build_corsika_argv(job, mesh_paths, ecuts, config)
        try
            executor(argv, job)
        catch e
            @warn "CORSIKA dispatch failed for event $(job.event_id) shower $(job.decay_id)" exception=e
        end
    end
end

"""
    corsika_run!(frames::TamboFrames, config::Dict, base_outdir;
                executor=nothing, prefix="corsika")

Orchestrate CORSIKA 8 (`tambo_shower`) over a `TamboFrames`. Strategy-
dispatched: handles both `NeutrinoInjection` (one shower per non-neutrino
decay product) and `CosmicRayInjection` (one shower per primary).

Steps performed in order:

1. Stamps `config` onto the M frame at `m[prefix]`, and the running TamboSim
   version at `m["provenance"][prefix]`.
2. Dumps `obs_surface.ply` and (optionally) `terrain.ply` under
   `base_outdir`.
3. Enumerates jobs via [`plan_corsika_jobs`](@ref) — deterministic given
   `config["seed"]`.
4. Stamps each Q frame with `q["corsika_directories"]` listing *all*
   shower outdirs planned for that event. Always done — downstream
   `read_corsika_hits!` depends on it.
5. For each job, builds argv via [`build_corsika_argv`](@ref) and hands
   it to `executor(argv, job)`.
6. Removes the mesh PLYs on exit if `executor === run_local`; leaves
   them in place otherwise (other executors may run later).

# Executor selection

If `executor` is `nothing` (default), it is resolved from
`config["executor"]`. Built-ins: `"run_local"` (default), `"run_sbatch"`
(requires `executor_sbatch_prefix`), `"dump_to_file"` (requires
`executor_dump_path`). A Julia caller may pass a function directly
instead.

# Caller patterns

```julia
# Run locally inline:
corsika_run!(frames, config, base_outdir)

# Cluster submit:
corsika_run!(frames, config, base_outdir;
            executor=run_sbatch(config["executor_sbatch_prefix"]))

# Dump jobs.jsonl for an external scheduler:
open("jobs.jsonl", "w") do io
    corsika_run!(frames, config, base_outdir; executor=dump_to_file(io))
end

# Collect, filter, dispatch yourself:
records = []
corsika_run!(frames, config, base_outdir; executor=collect_jobs(records))
records = filter(r -> r.job.primary.energy > 1u"PeV", records)
for r in records; run(Cmd(r.argv)); end
```

# Intent vs actuality

Q-frame `corsika_directories` always reflects the *full* job list from
`plan_corsika_jobs`, regardless of what the executor actually dispatches.

# Config keys
`config` is checked against [`CORSIKA_CONFIG_KEYS`](@ref) before anything
else happens: an unrecognized key is ignored with a warning (an error from
TamboSim 2.0).
- `"corsika_path"`, `"site_file"`, `"em_ecut"`, `"mu_ecut"`, `"hadron_ecut"` — required
- `"seed"` — optional; randomized + stored if missing
- `"gamma_ecut"`, `"pi0_ecut"`, `"hadron_model"`, `"thinning"`, `"nevent"`,
  `"force_overwrite"`, `"time_command"` — optional, see [`build_corsika_argv`](@ref)
- `"use_terrain_mesh"`, `"max_radius_km"`, `"watertight_depth_km"` — optional
- `"executor"`, `"executor_sbatch_prefix"`, `"executor_dump_path"` — optional
- `"FLUPRO"`, `"FLUFOR"` — accepted but not read; the caller exports them
"""
function corsika_run!(
    frames::TamboFrames,
    config::Dict,
    base_outdir;
    executor=nothing,
    prefix::String="corsika",
)
    check_corsika_config(config)
    _gamma_ecut(config)  # a bad value fails here, before any mesh is written
    _pi0_ecut(config)
    m_frame = _get_last_frame(frames, 'M')
    g_frame = m_frame.g_frame
    d_frame = m_frame.d_frame
    m_frame[prefix] = config
    _stamp_provenance!(m_frame, prefix)

    if !haskey(config, "seed")
        @warn "Deciding seed via RNG and adding to configuration"
        config["seed"] = rand(UInt32)
    end

    use_terrain_mesh = get(config, "use_terrain_mesh", true)
    mkpath(base_outdir)
    obs_mesh_path     = joinpath(base_outdir, "obs_surface.ply")
    terrain_mesh_path = use_terrain_mesh ? joinpath(base_outdir, "terrain.ply") : ""
    dump_to_ply(d_frame, obs_mesh_path)

    # Crop the terrain mesh to a disk of radius `max_radius_km` 
    # around the site (fewer triangles for CORSIKA), then close
    # the open patch with a `watertight_depth_km`-deep skirt. `max_radius_km`
    # absent => no crop (full topography). `watertight_depth_km` only has an
    # effect once the crop opens the mesh; default 10 km matches prior behavior.
    max_radius_km      = get(config, "max_radius_km", nothing)
    watertight_depth_m = get(config, "watertight_depth_km", 10.0) * 1_000.0  # km -> m
    use_terrain_mesh && dump_to_ply(g_frame, terrain_mesh_path;
                                    max_radius_km=max_radius_km,
                                    watertight_depth_m=watertight_depth_m)
    mesh_paths = (obs=obs_mesh_path, terrain=terrain_mesh_path)

    jobs = plan_corsika_jobs(frames, config, base_outdir)

    by_event = Dict{Int, Vector{String}}()
    for j in jobs
        push!(get!(by_event, j.event_id, String[]), j.outdir)
    end
    for q in frames.q_frames
        event_id = q["event_id"]
        haskey(by_event, event_id) || continue
        q["corsika_directories"] = by_event[event_id]
    end

    ecuts = SVector{3, Float64}([config["em_ecut"], config["mu_ecut"], config["hadron_ecut"]]) * u"GeV"

    # Decide whether to clean up meshes on exit. Only run_local is guaranteed
    # to have finished its work before this function returns.
    cleanup_meshes = executor === run_local ||
                     (isnothing(executor) && get(config, "executor", "run_local") == "run_local")

    try
        if !isnothing(executor)
            _run_jobs(jobs, mesh_paths, ecuts, config, executor)
        else
            name = get(config, "executor", "run_local")
            if name == "run_local"
                _run_jobs(jobs, mesh_paths, ecuts, config, run_local)

            elseif name == "run_sbatch"
                haskey(config, "executor_sbatch_prefix") ||
                    error("executor=run_sbatch requires executor_sbatch_prefix in [corsika]")
                _run_jobs(jobs, mesh_paths, ecuts, config,
                          run_sbatch(config["executor_sbatch_prefix"]))

            elseif name == "dump_to_file"
                haskey(config, "executor_dump_path") ||
                    error("executor=dump_to_file requires executor_dump_path in [corsika]")
                open(config["executor_dump_path"], "w") do io
                    _run_jobs(jobs, mesh_paths, ecuts, config, dump_to_file(io))
                end

            else
                error("Unknown executor: $name. Built-ins: run_local, run_sbatch, dump_to_file")
            end
        end

    finally
        if cleanup_meshes
            rm(obs_mesh_path; force=true)
            !isempty(terrain_mesh_path) && rm(terrain_mesh_path; force=true)
        end
    end

end
