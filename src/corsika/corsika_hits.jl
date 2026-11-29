"""
    _traceback_cap(p::Particle) -> (max_air_distance, max_rock_grammage)

Per-particle limits on how far the straight-line projection in
[`_corsika_module_hit`](@ref) may be trusted. The projection assumes a
particle travels in a straight line from where CORSIKA recorded it to a
detector module — only physical out to the distance the particle could
actually have covered. EM particles (the shower bulk) shower out almost
immediately, so they get a short air budget and a near-zero rock budget;
muons penetrate far, so their rock budget reuses the energy-aware
[`particle_rock_range`](@ref).

Returns `(max_air_distance, max_rock_grammage)`: a candidate hit whose
traceback exceeds either budget is treated as a projection artifact and
dropped. These are physics constants, baked in like [`particle_masses`](@ref);
a finer energy-dependent treatment for the EM / hadron caps can come later.
"""
function _traceback_cap(p::Particle)
    p.pdg in (EMinus, EPlus, Gamma) && return (300.0u"m", 5.0u"g/cm^2")
    p.pdg in (MuMinus, MuPlus) &&
        return (5.0u"km", particle_rock_range(p.energy, p.pdg) |> u"g/cm^2")
    return (1.0u"km", 100.0u"g/cm^2")   # hadrons and everything else
end

"""
    _corsika_module_hit(event::CorsikaEvent, det_bvh, topo_bvh) -> NamedTuple | nothing

Project a single `CorsikaEvent` onto the detector-unit OBB BVH `det_bvh`
and return a hit record `(particle, module_index, weight)`, or `nothing`
if the particle's trajectory does not pass through any module.

Each detector OBB straddles its terrain triangle by ±DETECTOR_HEIGHT, so
a particle recorded at that triangle lies inside the module's volume.
The reverse-ray branch drifts the particle backward to the entry face
(sky side) of the OBB, giving a consistent "when did this particle
enter the detector" timestamp. The forward-ray branch is a fallback for
floating-point edge cases and the rare event where the recorded
crossing and the hit module are on adjacent triangles.

The straight-line projection is only physical over a short range, so a
candidate hit is dropped when its traceback exceeds the per-particle
budget from [`_traceback_cap`](@ref) — either too far through air, or
through too much rock (measured against the topography mesh `topo_bvh`
by [`rock_traversed`](@ref)). Without this guard the projection happily
traces a particle kilometres through solid rock onto a module on the far
side of the mountain.
"""
function _corsika_module_hit(event::CorsikaEvent, det_bvh, topo_bvh)
    ray = Ray(event.particle)
    rev = reverse(ray)
    ixs = intersect_all(det_bvh, rev)
    if !isempty(ixs)
        used, ix, sign = rev, last(ixs), -1
    else
        ixs = intersect_all(det_bvh, ray)
        isempty(ixs) && return nothing
        used, ix, sign = ray, first(ixs), +1
    end

    # Reject unphysical tracebacks: the straight-line projection onto a
    # module is only trustworthy out to the distance the particle could
    # plausibly have traveled straight (see `_traceback_cap`).
    max_air, max_rock = _traceback_cap(event.particle)
    rock_len, rock_gram = rock_traversed(used, topo_bvh; cap = ix.distance)
    ((ix.distance - rock_len) > max_air || rock_gram > max_rock) && return nothing

    p = event.particle
    corrected_time = p.time + sign * ix.distance / p.speed
    corrected_particle = Particle(p.pdg, p.energy, ix.point, p.direction,
                                  corrected_time, p.speed)
    return (particle=corrected_particle,
            module_index=ix.index,
            weight=event.weight)
end

# All hits of one event dir without de-thinning: each particle projected once.
function _event_hits(event_dir, cs, det_bvh, topo_bvh)
    hits = CorsikaHitRec[]
    for event in read_corsika_mesh(event_dir, cs)
        hit = _corsika_module_hit(event, det_bvh, topo_bvh)
        isnothing(hit) || push!(hits, hit)
    end
    return hits
end

"""
    CORSIKA_HITS_CONFIG_KEYS

The keys `[corsika_hits]` may hold, i.e. those [`read_corsika_hits!`](@ref)
reads. [`check_corsika_hits_config`](@ref) rejects any other key.
"""
const CORSIKA_HITS_CONFIG_KEYS = ("dethin", "seed", "dethin_epsilon", "dethin_s_min", "dethin_s_max")

"""
    check_corsika_hits_config(config::AbstractDict) -> nothing

Throw an error naming any key of a `[corsika_hits]` table not in
[`CORSIKA_HITS_CONFIG_KEYS`](@ref).
"""
check_corsika_hits_config(config::AbstractDict) =
    _check_config_keys("[corsika_hits]", config, CORSIKA_HITS_CONFIG_KEYS)

"""
    read_corsika_hits!(frames::TamboFrames, config::Dict=Dict{String,Any}();
                       cs=nothing, prefix::String="corsika_hits") -> nothing

Read CORSIKA shower output for every Q frame stamped with
`q["corsika_directories"]` (by [`corsika_run!`](@ref)), project each
recorded particle onto the detector-unit OBBs in the latest D frame,
and stamp `q["corsika_hits"]` with the resulting hit records.

# Arguments
- `frames`: a `TamboFrames` whose latest M frame's parent G frame
  carries a coordinate system and whose D frame carries
  `"detector_unit_bvh"` (place units via `place_detector_units` /
  `examples/templates/2_create_detector.jl` first).
- `config`: configuration table (e.g. the `[corsika_hits]` TOML section),
  stamped onto the M frame at `m[prefix]` for provenance. All keys are
  optional:
  - `"dethin"` (default `true`): resample thinned particles (weight > 1)
    into weight-1 clones per panel instead of projecting them once with
    their full weight; see [`resample_shower_hits`](@ref) and
    `src/corsika/corsika_dethin.jl`. Unthinned particles give the same hits
    either way. Needs each thinned shower's `primary/` output for the shower
    axis. Set to `false` for the plain projection. The value used is written
    back into `config`.
  - `"seed"`: base seed for de-thinning. If absent when `"dethin"` is set,
    one is drawn and written back into `config`, as in
    [`corsika_run!`](@ref). Each (shower, panel) pair draws from its own
    stream, keyed by the shower's `event_XXXXXX/shower_N` path and the panel
    index, so results do not depend on thread count or on where the showers
    are stored, and masking the hits to a subset of panels is the same as
    de-thinning that subset.
  - `"dethin_epsilon"` (default `0.15`), `"dethin_s_min"` (default `4.0`, m),
    `"dethin_s_max"` (default `30.0`, m): sampling-region side as a fraction
    of core distance, and its bounds. With `"dethin"` set, the defaults used
    are written back into `config`.
- `cs`: target `CoordinateSystem` for transformed particle positions.
  Defaults to `m_frame.g_frame["cs"]`.
- `prefix`: M-frame key under which `config` is stamped. Defaults to
  `"corsika_hits"`.

# Behavior
- Multi-threaded over Q frames via `Threads.@threads :dynamic`. Thread count
  is whatever Julia was started with (`JULIA_NUM_THREADS` / `--threads`); no
  config knob. Each task writes only to its own Q frame's `corsika_hits` and
  a thread-local vector, so no locking is required.
- Q frames missing `"corsika_directories"` are skipped silently.
- Per-shower paths in `corsika_directories` are reduced to their unique
  parent (event-level) dirs before reading; this works because
  `corsika_run!`'s outdir convention places `shower_<n>/` directly
  under `event_<id>/`, and `read_corsika_mesh` expects the event-level
  dir.
- Incomplete showers (missing `summary.yaml`) are skipped per
  `read_corsika_mesh`'s sentinel.
- An event dir that fails to read (e.g. no completed showers, or, with
  de-thinning, a thinned shower without `primary/`) is skipped with a
  warning and contributes no hits.

# Output
Stamps each handled Q frame with
`q["corsika_hits"]::Vector{CorsikaHitRec}` of
`(particle::Particle, module_index::Int, weight::Float64)` entries —
one per particle that intersected a detector OBB (with `"dethin"` set,
one per clone, weight 1).
"""
function read_corsika_hits!(
    frames::TamboFrames,
    config::Dict=Dict{String,Any}();
    cs=nothing,
    prefix::String="corsika_hits",
)
    check_corsika_hits_config(config)
    m_frame = _get_last_frame(frames, 'M')
    g_frame = m_frame.g_frame
    d_frame = m_frame.d_frame
    m_frame[prefix] = config

    dethin = get!(config, "dethin", true)
    if dethin && !haskey(config, "seed")
        @warn "Deciding de-thinning seed via RNG and adding to configuration"
        config["seed"] = rand(UInt32)
    end
    dethin_kwargs = !dethin ? (;) : (
        seed  = config["seed"],
        ε     = get!(config, "dethin_epsilon", 0.15),
        s_min = get!(config, "dethin_s_min", 4.0) * u"m",
        s_max = get!(config, "dethin_s_max", 30.0) * u"m",
    )

    haskey(d_frame, "detector_unit_bvh") || error(
        "read_corsika_hits!: D frame is missing \"detector_unit_bvh\". " *
        "Run place_detector_units (or examples/templates/2_create_detector.jl) " *
        "on the geometry before calling this function."
    )
    detector_unit_bvh = d_frame["detector_unit_bvh"]

    haskey(g_frame, "bvh") || error(
        "read_corsika_hits!: G frame is missing \"bvh\" (topography mesh). " *
        "The traceback guard needs it to reject hits traced through rock."
    )
    topo_bvh = g_frame["bvh"]

    if isnothing(cs)
        cs = g_frame["cs"]
    end

    units = detector_unit_bvh.triangles   # the OBBs, in module_index order

    Threads.@threads :dynamic for i in eachindex(frames.q_frames)
        q = frames.q_frames[i]
        haskey(q, "corsika_directories") || continue
        event_dirs = unique(dirname.(q["corsika_directories"]))

        hits = CorsikaHitRec[]
        for d in event_dirs
            isdir(d) || continue
            # A failing event dir contributes no hits, rather than some of them.
            dir_hits = try
                dethin ? _dethinned_event_hits(d, cs, units, detector_unit_bvh,
                                               topo_bvh; dethin_kwargs...) :
                         _event_hits(d, cs, detector_unit_bvh, topo_bvh)
            catch err
                @warn "read_corsika_hits!: skipping event dir" dir=d exception=err
                continue
            end
            append!(hits, dir_hits)
        end
        q["corsika_hits"] = hits
    end
    return nothing
end
