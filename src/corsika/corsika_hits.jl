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
        return (5.0u"km", particle_rock_range(p.pdg, p.energy) |> u"g/cm^2")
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
- `config`: configuration table stamped onto the M frame at
  `m[prefix]` for provenance. Currently no fields are consulted; the
  positional matches the shape of [`corsika_run!`](@ref) and other
  frame-level orchestrators (`inject!`, `proposal_propagation!`).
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

# Output
Stamps each handled Q frame with
`q["corsika_hits"]::Vector{NamedTuple}` of
`(particle::Particle, module_index::Int, weight::Float64)` entries —
one per particle that intersected a detector OBB.

Also records, at `m["provenance"][prefix]`, the running TamboSim version
(`"tambosim"`) and the distinct `tambo_shower` builds that made the showers
(`"corsika_build"`, from each shower's `provenance.yaml`).
"""
function read_corsika_hits!(
    frames::TamboFrames,
    config::Dict=Dict{String,Any}();
    cs=nothing,
    prefix::String="corsika_hits",
)
    m_frame = _get_last_frame(frames, 'M')
    g_frame = m_frame.g_frame
    d_frame = m_frame.d_frame
    m_frame[prefix] = config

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

    HitRec = NamedTuple{(:particle, :module_index, :weight),
                       Tuple{Particle{Float64}, Int, Float64}}

    # Per-Q provenance.yaml contents, merged after the loop (see _merge_corsika_builds).
    shower_builds = [Set{Any}() for _ in eachindex(frames.q_frames)]

    Threads.@threads :dynamic for i in eachindex(frames.q_frames)
        q = frames.q_frames[i]
        haskey(q, "corsika_directories") || continue
        for sd in q["corsika_directories"]
            b = _shower_build(sd)
            isnothing(b) || push!(shower_builds[i], b)
        end
        event_dirs = unique(dirname.(q["corsika_directories"]))

        hits = HitRec[]
        for d in event_dirs
            isdir(d) || continue
            events = try
                read_corsika_mesh(d, cs)
            catch err
                @warn "read_corsika_hits!: skipping event dir" dir=d exception=err
                continue
            end
            for event in events
                hit = _corsika_module_hit(event, detector_unit_bvh, topo_bvh)
                isnothing(hit) || push!(hits, hit)
            end
        end
        q["corsika_hits"] = hits
    end
    _stamp_provenance!(m_frame, prefix;
                       corsika_build=_merge_corsika_builds(reduce(union!, shower_builds; init=Set{Any}())))
    return nothing
end

"""
    _shower_build(shower_dir::String) -> Union{String, Symbol, Nothing}

Raw `provenance.yaml` contents of one completed shower, `:missing` if the
shower predates `tambo_shower` writing that file, or `nothing` if the shower
did not complete. Completion uses the same `particles/summary.yaml` sentinel
as [`read_corsika_mesh`](@ref), so a job that died early is not mistaken for
an older build.
"""
function _shower_build(shower_dir::String)
    isfile(joinpath(shower_dir, "particles", "summary.yaml")) || return nothing
    f = joinpath(shower_dir, "provenance.yaml")
    return isfile(f) ? read(f, String) : :missing
end

"""
    _merge_corsika_builds(raw) -> Vector{Any}

Parse the distinct [`_shower_build`](@ref) results into the list stamped at
`m["provenance"]["corsika_hits"]["corsika_build"]`: one `Dict` per distinct
`tambo_shower` build, `"unknown"` for showers written before `provenance.yaml`
existed, and `"unreadable"` for a file that does not parse to a mapping. Warns
when the showers were made by more than one build.
"""
function _merge_corsika_builds(raw)
    builds = Any[]
    for r in sort!(collect(raw); by=string)
        b = if r === :missing
            "unknown"
        else
            parsed = try
                YAML.load(r; dicttype=Dict{String,Any})
            catch
                nothing
            end
            parsed isa Dict ? parsed : "unreadable"
        end
        b in builds || push!(builds, b)
    end
    length(builds) > 1 && @warn "read_corsika_hits!: showers were made by more than one tambo_shower build" builds
    return builds
end
