# =============================================================================
# Injection outcome codes
#
# Why an injected event carries no weight, stored as the `id` of its initial state
# (0 for an event that has a phase-space point). The event still counts in
# `nevent`. Problems in the transport itself are not codes: they raise an error
# and stop the run.
#
# The trajectory has no path through matter (the initial state is null: its
# energy and position are NaN, its direction is kept):
#   -1  INJECTION_NO_VISIBLE_TRIANGLES   No detector triangle faces the sampled
#       direction without being shadowed by terrain. Also used by cosmic-ray
#       injection.
#   -2  INJECTION_NO_INTERSECTIONS       The ray traced back from the detector
#       hits nothing: the direction comes from the sky.
#   -3  INJECTION_AIR_ONLY               The ray crosses only air apart from the
#       detector's own ground, which `mask_helper` masks.
#   -4  INJECTION_INSUFFICIENT_INTERSECTIONS   Fewer than two intersections are
#       left after masking. A ray that starts and ends outside a closed surface
#       crosses it an even number of times, so on a closed mesh this does not
#       happen: it points at a hole in the mesh.
#
# The neutrino's chain through the Earth ends without a final state:
#   -5  INJECTION_ABSORBED               The chain is absorbed (the initial state
#       is null): a muon stops before its box, a ν_e has a CC (its electron is not
#       transported), or a charged lepton is made at or near rest.
#   -6  INJECTION_TRACE_MISMATCH         A charged lepton's own trace toward the
#       detector ends before its box, or crosses nothing (the initial state is
#       null). Its trace and the neutrino's disagree about the geometry; this
#       should not happen, and is also counted in `propagation_anomalies`.
#   -7  INJECTION_BELOW_THRESHOLD        The neutrino reaches its stop below
#       TauRunner's differential cross-section table (1 TeV), so no interaction is
#       forced. A deliberate lower limit: such neutrinos are below TAMBO's range.
#       The initial state keeps its energy and position.
# =============================================================================
const INJECTION_NO_VISIBLE_TRIANGLES = -1
const INJECTION_NO_INTERSECTIONS = -2
const INJECTION_AIR_ONLY = -3
const INJECTION_INSUFFICIENT_INTERSECTIONS = -4
const INJECTION_ABSORBED = -5
const INJECTION_TRACE_MISMATCH = -6
const INJECTION_BELOW_THRESHOLD = -7

"""
    DetectorProperties{T}

A struct holding pre-computed detector properties for efficient injection.

Pre-computing these properties once and reusing them across many injection events
significantly improves performance compared to computing them on-the-fly.

# Fields
- `triangles::Vector{Triangle{T}}`: The detector triangles.
- `normals::Vector{Direction{T}}`: Pre-computed normals for each triangle.
- `bvh::BVHTree{T}`: Pre-built BVH acceleration structure.
- `areas::Vector{Quantity{T,ldim^2,typeof(u"m^2")}}`: Pre-computed areas for each triangle.
"""
struct DetectorProperties{T<:Real}
    triangles::Vector{Triangle{T}}
    normals::Vector{Direction{T}}
    bvh::BVHTree{T}
    areas::Vector{Quantity{T,ldim^2,typeof(u"m^2")}}
end

"""
    precompute_detector_properties(topography, detector_region) -> DetectorProperties

Pre-computes detector properties for efficient injection.

# Arguments
- `topography`: Full topography mesh (vector of triangles).
- `detector_region`: Integer indices of detector triangles within `topography`.

# Returns
- `DetectorProperties{T}`: Pre-computed triangles, normals, BVH, and areas.
"""
function precompute_detector_properties(
    topography::Vector{Triangle{T}},
    detector_region
) where {T<:Real}
    triangles = topography[detector_region]
    normals = normal.(triangles)
    bvh = BVHTree(triangles)
    areas = area.(triangles)
    return DetectorProperties{T}(triangles, normals, bvh, areas)
end

"""
    _create_null_neutrino_result(
        pdg::Int,
        error_code::Int,
        d::Direction{T},
        cs::CoordinateSystem,
        ::Type{T}
    ) where {T<:Real}

Creates a null result tuple for failed injection events.

# Arguments
- `pdg`: The PDG ID of the particle.
- `error_code`: An error code indicating the failure reason.
- `d`: The sampled direction for this event (preserved in the null result).
- `cs`: The coordinate system for the null coordinate.
- `T`: The numeric type parameter.

# Returns
- A tuple of (initial_state, null_particle, null_particle, nothing).
"""
function _create_null_neutrino_result(
    pdg::Int,
    error_code::Int,
    d::Direction{T},
    cs::CoordinateSystem,
    ::Type{T}
) where {T<:Real}
    coord = Coordinate([NaN, NaN, NaN].*u"m", cs)
    initial_state = Particle(error_code, ParticleType(pdg), NaN*u"GeV", coord, d)
    return initial_state, Particle(T), Particle(T), nothing
end

"""
    sample_detector_point(
        triangles::Vector{Triangle{T}},
        normals::Vector{Direction{T}},
        areas::Vector{Quantity{T,ldim^2,typeof(u"m^2")}},
        bvh::BVHTree{T},
        d::Direction{T},
        cs::CoordinateSystem,
        epsilon
    ) where {T<:Real}

Samples a point on the detector surface based on visible area weighting.

# Returns
- `(point, visible_areas)` if successful, `(nothing, nothing)` if no visible triangles.
"""
function sample_detector_point(
    triangles::Vector{Triangle{T}},
    normals::Vector{Direction{T}},
    areas::Vector{Quantity{T,ldim^2,typeof(u"m^2")}},
    bvh::BVHTree{T},
    d::Direction{T},
    cs::CoordinateSystem,
    epsilon
) where {T<:Real}
    geometric_mask = geometric_triangle_weight(triangles, d, normals, bvh)

    if sum(geometric_mask) == 0
        return nothing, nothing
    end

    perp_areas = [-dot(norm.point, d.point) * a for (norm, a) in zip(normals, areas)]
    visible_areas = geometric_mask .* perp_areas
    tri = sample(triangles, Weights(ustrip.(visible_areas)))
    x = sample(tri)
    revd = reverse(d)
    p = Coordinate(x.point + revd.point * epsilon, cs)

    return p, visible_areas
end

"""
    validate_earth_trajectory(prem, bvh, detector_region, p, revd) -> (intersections, error_code)

Validates a particle trajectory through the Earth model.

# Returns
- `(intersections, 0)` if valid, `(nothing, error_code)` if invalid.
"""
function validate_earth_trajectory(
    prem,
    bvh::BVHTree{T},
    detector_region,
    p::Coordinate{T},
    revd::Direction{T}
) where {T<:Real}
    ray = Ray(p, revd)
    intersections = intersect_all(prem, bvh, ray)

    if isempty(intersections)
        return nothing, INJECTION_NO_INTERSECTIONS
    end

    mask = mask_helper(intersections, detector_region, revd)
    filtered = @views intersections[mask]

    if sum(mask) == 0
        return nothing, INJECTION_AIR_ONLY
    end

    if length(filtered) < 2
        return nothing, INJECTION_INSUFFICIENT_INTERSECTIONS
    end

    return filtered, 0
end

"""
    force_interaction_vertex(close_state, prof, end_point, cs, d, rng; eout, sigma_tot)
        -> (final_state, cd, density)

Places the forced charged-current vertex of the neutrino `close_state`, drawn
with `rng`, and returns the outgoing charged lepton `final_state`, with energy
`eout`, there.
The vertex is placed as the neutrino, with CC + NC cross section `sigma_tot`, is
absorbed across the forced region, more often near its far end; `sigma_tot = 0`
places it uniformly in column depth.

The forced region is the rest of the track, from where the neutrino stopped
(`close_state.position`) to END (`end_point`), and its column depth is read from
the track's profile `prof`, the one the neutrino was transported over. The stop
is decided in one place, `_neutrino_stop`, so natural transport and the forcing
tile the track wherever the stop falls: no overlap, and no gap between the
neutrino's stop and the start of the forced region.

`cd` is the column depth of the forced region and `density` the density at the
vertex. The final state's time is zero: a lepton's clock starts at the
interaction that makes it.
"""
function force_interaction_vertex(
    close_state::Particle,
    prof,
    end_point::Coordinate,
    cs::CoordinateSystem,
    d::Direction{T},
    rng::AbstractRNG;
    eout,
    sigma_tot,
) where {T<:Real}
    revd = reverse(d)
    λ = sigma_tot > 0.0u"cm^2" ? uconvert(u"g/cm^2", ISOSCALAR_NUCLEON_MASS / sigma_tot) : Inf * u"g/cm^2"
    pdg_out = _charged_partner(close_state.pdg)

    # The forced region: from the neutrino's stop to END, for every flavor.
    forced_length = _dist_from_end(end_point, close_state.position)
    forced_length > 0.0u"m" ||
        error("force_interaction_vertex: the neutrino stopped at END; nothing left to force over")
    cd = _Xcd_of_e(prof, forced_length)
    distance = _e_of_Xcd(prof, _vertex_column_depth(cd, λ, rng))
    density = _density_at(prof, distance)

    pout = Coordinate(end_point.point + revd.point * distance, cs)
    final_state = Particle(pdg_out, eout, pout, d)

    return final_state, cd, density
end

"""
    _cc_interaction(close_state, rng, trxs = _tr_xs[]) -> (sigma, eout, dsigma)

Charged-current cross section `sigma` of `close_state`, an outgoing-lepton
energy `eout` drawn with `rng` from its differential cross section, and that differential
cross section `dsigma`, dσ/dz at the drawn lepton energy fraction z
([`_lepton_energy_fraction`](@ref)). All three come from TauRunner's cross
sections, the ones `propagate_through_the_earth!` moves the neutrino with, so
the forced interaction and the natural ones share one cross section.
"""
function _cc_interaction(close_state::Particle, rng::AbstractRNG, trxs = _tr_xs[])
    E = ustrip(u"eV", close_state.energy)
    tr_p = TR.Particle(TR.ParticleType(Int(close_state.pdg)), E, 0.0, trxs)
    nutype = _nutype(close_state.pdg)
    sigma = _tr_area(TR.total_cross_section(trxs, E, nutype, :CC))
    TR.interact!(tr_p, :CC; rng)
    z = _lepton_energy_fraction(E, tr_p.energy)
    # TauRunner tabulates dσ/dz and its differential_cross_section returns the table
    # divided by E (a dσ/dE_out); times E gives the table back.
    dsigma = _tr_area(E * TR.differential_cross_section(trxs, E, z, nutype, :CC))
    return sigma, _tr_energy(tr_p.energy), dsigma
end

"""
    _lepton_energy_fraction(E_in, E_out) -> z

The fraction z = 1 − y of the neutrino energy `E_in` that TauRunner's `interact!`
gave the outgoing lepton, read back from the energy `E_out` it set (both in eV).
`interact!` draws z and sets E_out = z (E_in − EMIN) + EMIN.
"""
_lepton_energy_fraction(E_in, E_out) = (E_out - TR.Particles.EMIN) / (E_in - TR.Particles.EMIN)

"""
    _total_cross_section(nu, trxs = _tr_xs[]) -> Quantity{cm^2}

CC + NC cross section of the neutrino `nu` from TauRunner's cross sections, the
one that sets how fast the propagation absorbs it.
"""
function _total_cross_section(nu::Particle, trxs = _tr_xs[])
    E = ustrip(u"eV", nu.energy)
    nutype = _nutype(nu.pdg)
    return _tr_area(TR.total_cross_section(trxs, E, nutype, :CC) + TR.total_cross_section(trxs, E, nutype, :NC))
end

"TauRunner's name for the neutrino type of `pdg`: \"nu\" or \"nubar\"."
_nutype(pdg) = Int(pdg) < 0 ? "nubar" : "nu"

"""
    _forced_energy_range(trxs = _tr_xs[]) -> (E_min, E_max)

The neutrino energies at which TauRunner tabulates the CC differential cross
section (1 TeV to 10¹² GeV for CSMS), from which `_cc_interaction` draws the
lepton energy. Outside them the table returns its edge value, so a neutrino that
reaches its stop below `E_min` is not forced to interact, and one above `E_max`
is an error.
"""
function _forced_energy_range(trxs = _tr_xs[])
    cc = [spl for ((_, _, interaction), spl) in trxs.differential_splines if interaction == :CC]
    lo = maximum(spl -> first(spl.tx), cc)
    hi = minimum(spl -> last(spl.tx), cc)
    return _tr_energy(exp(lo)), _tr_energy(exp(hi))
end

"""
Internal implementation of inject_neutrino_event containing the core logic.
"""
function _inject_neutrino_event_impl(
    pdg::Int,
    prem,
    bvh::BVHTree{T},
    cs::CoordinateSystem{T},
    detector_region,
    as::UniformAngularSampler,
    pl::UnitfulPowerLawSampler,
    detector_triangles::Vector{Triangle{T}},
    detector_normals::Vector{Direction{T}},
    detector_bvh::BVHTree{T},
    detector_areas::Vector{Quantity{T,ldim^2,typeof(u"m^2")}},
    epsilon,
    tr_seed,
) where {T<:Real}

    # Sample direction for neutrino trajectory
    d = rand(as, cs)

    # Sample point on detector surface
    p, visible_areas = sample_detector_point(
        detector_triangles, detector_normals, detector_areas,
        detector_bvh, d, cs, epsilon
    )

    if isnothing(p)
        return _create_null_neutrino_result(pdg, INJECTION_NO_VISIBLE_TRIANGLES, d, cs, T)
    end

    # Validate trajectory through Earth
    revd = reverse(d)
    intersections, error_code = validate_earth_trajectory(prem, bvh, detector_region, p, revd)

    if isnothing(intersections)
        return _create_null_neutrino_result(pdg, error_code, d, cs, T)
    end

    # Sample energy and create initial state at the Earth entry point — the
    # last intersection going backward along the ray from the detector.
    initial_energy = rand(pl)
    earth_entry = last(intersections).point
    initial_state = Particle(ParticleType(pdg), initial_energy, earth_entry, d)

    # END of the track, the detector-side (closest) intersection, and the column
    # depth back from it: built once, shared by the through-Earth step and the forcing.
    end_point = first(intersections).point
    prof = _build_column_depth_profile(intersections, prem, revd)

    # Everything from here on is drawn from the event's own random state, so the
    # event replays from its sampled trajectory, energy and `tr_seed` alone.
    tr_seed = something(tr_seed, rand(UInt32))
    rng = _seed_event_rng(tr_seed)

    local close_state, final_state, point
    try
        finals, ended = propagate_through_the_earth!(initial_state, prof, end_point, prem, bvh, rng)

        # NeutrinoInjection carries a single injection_final_state.
        length(finals) > 1 &&
            error("_inject_neutrino_event_impl: propagate_through_the_earth! returned " *
                  "$(length(finals)) final states; NeutrinoInjection supports one")
        # No final state: `ended` says why (INJECTION_ABSORBED or INJECTION_TRACE_MISMATCH).
        isempty(finals) && return _create_null_neutrino_result(pdg, ended, d, cs, T)
        close_state = finals[1]

        theta, phi = cart_to_sph(d)
        area = sum(visible_areas)

        # Handle charged lepton output (no forced interaction needed):
        # the neutrino was converted upstream during Earth transit.
        if abs(Int(close_state.pdg)) + 1 == abs(Int(pdg))
            point = UpstreamNeutrinoInteractionPoint(initial_energy, theta, phi, area)
            return initial_state, close_state, close_state, point
        end

        E_min, E_max = _forced_energy_range()
        if close_state.energy < E_min
            below = Particle(INJECTION_BELOW_THRESHOLD, initial_state.pdg, initial_state.energy,
                             initial_state.position, initial_state.direction)
            return below, close_state, Particle(T), nothing
        end
        close_state.energy <= E_max || error(
            "_inject_neutrino_event_impl: the neutrino reached its stop at $(close_state.energy), " *
            "above TauRunner's differential cross-section table (up to $E_max)")

        # Force a CC interaction over the rest of the track, with the END, the
        # profile and the cross sections the through-Earth step used.
        sigma, eout, dsigma = _cc_interaction(close_state, rng)
        sigma_tot = _total_cross_section(close_state)
        final_state, cd, density = force_interaction_vertex(
            close_state, prof, end_point, cs, d, rng; eout, sigma_tot
        )

        point = ForcedNeutrinoInteractionPoint(
            initial_energy, theta, phi, area,
            cd |> u"g/cm^2", density, sigma, dsigma, sigma_tot,
        )
    catch
        # Never drop an event silently: it would still count in nevent and pull every
        # weight down. A failure here is a bug or an unhandled corner of TauRunner or
        # PROPOSAL, so say which event it was and stop.
        @error "Event injection failed" pdg initial_energy direction = d tr_seed
        rethrow()
    end

    return initial_state, close_state, final_state, point
end

"""
    inject_neutrino_event(
        pdg::Int,
        prem,
        bvh::BVHTree{T},
        cs::CoordinateSystem{T},
        detector_region,
        topography::Vector{Triangle{T}},
        as::UniformAngularSampler,
        pl::UnitfulPowerLawSampler;
        detector_triangles::Union{Vector{Triangle{T}}, Nothing}=nothing,
        detector_normals::Union{Vector{Direction{T}}, Nothing}=nothing,
        detector_bvh::Union{BVHTree{T}, Nothing}=nothing,
        detector_areas::Union{Vector{Quantity{T,ldim^2,typeof(u"m^2")}}, Nothing}=nothing,
        epsilon=1e-6*u"m",
        tr_seed=nothing
    ) -> Tuple{Particle, Particle, Particle, Union{PhaseSpacePoint, Nothing}}

Simulates the injection and initial interaction of a neutrino into the Earth.

This function performs several steps:
1. Samples a neutrino trajectory based on `as` and determines the detector element it targets.
2. Constructs the initial neutrino `Particle` state, sampling its energy from `pl`.
3. Propagates the neutrino through the Earth ([`propagate_through_the_earth!`](@ref))
   to its stop near the detector (`close_state`).
4. If the `close_state` is a neutrino, it forces a charged-current interaction
   over the rest of the track and determines the final state (`final_state`) and
   its interaction vertex.
5. Builds a `PhaseSpacePoint` recording the per-event phase-space coordinates
   needed for downstream weighting.

# Arguments
- `pdg::Int`: The PDG ID of the injected particle (e.g., neutrino).
- `prem`: PREM-style radial density model used by the propagation interface.
- `bvh::BVHTree{T}`: BVH over the full topography mesh, used for trajectory ↔ surface intersection.
- `cs::CoordinateSystem{T}`: ECEF-anchored coordinate system the geometry lives in.
- `detector_region`: indices of the topography triangles that make up the detector surface.
- `topography::Vector{Triangle{T}}`: full triangulated terrain mesh.
- `as::UniformAngularSampler`: Sampler for the angular distribution of injected particles.
- `pl::UnitfulPowerLawSampler`: Sampler for the energy distribution of injected particles.
- `detector_triangles::Union{Vector{Triangle{T}}, Nothing}`: Optional pre-computed detector triangles. If `nothing`, derived from `topography[detector_region]`.
- `detector_normals::Union{Vector{Direction{T}}, Nothing}`: Optional pre-computed detector normals. If `nothing`, computed from `detector_triangles`.
- `detector_bvh::Union{BVHTree{T}, Nothing}`: Optional pre-computed BVH for detector triangles. If `nothing`, built from `detector_triangles`.
- `detector_areas::Union{Vector{Quantity{T,ldim^2,typeof(u"m^2")}}, Nothing}`: Optional pre-computed detector areas. If `nothing`, computed from `detector_triangles`.
- `epsilon`: A small offset distance to avoid self-intersections when casting rays (default: 1e-6 m).
- `tr_seed`: Seed of the event's through-Earth propagation and forced
  interaction (see [`_seed_event_rng`](@ref)); drawn from the global RNG if
  `nothing`. Direction, detector point and energy come from the global RNG.

# Returns
- `Tuple{Particle, Particle, Particle, Union{PhaseSpacePoint, Nothing}}`:
    - `initial_state`: The initial `Particle` state at injection. Its `id` is 0, or,
      for an event without a `point`, the outcome code saying why (the
      `INJECTION_*` constants at the top of `src/injection/inject.jl`).
    - `close_state`: The output of the through-Earth propagation: the neutrino at
      its stop, or the charged lepton that reached its box.
    - `final_state`: The charged lepton made at the forced vertex, or the
      `close_state` if that is already a charged lepton.
    - `point`: A `PhaseSpacePoint` (forced-CC or upstream-converted) when the event
      succeeded, otherwise `nothing`.

A charged lepton's time counts from the interaction that made it (the forced
vertex, or the last CC upstream), so `final_state.time` is its flight time since
then. Neutrino times carry no meaning.
"""
function inject_neutrino_event(
    pdg::Int,
    prem,
    bvh::BVHTree{T},
    cs::CoordinateSystem{T},
    detector_region,
    topography::Vector{Triangle{T}},
    as::UniformAngularSampler,
    pl::UnitfulPowerLawSampler;
    detector_triangles::Union{Vector{Triangle{T}}, Nothing}=nothing,
    detector_normals::Union{Vector{Direction{T}}, Nothing}=nothing,
    detector_bvh::Union{BVHTree{T}, Nothing}=nothing,
    detector_areas::Union{Vector{Quantity{T,ldim^2,typeof(u"m^2")}}, Nothing}=nothing,
    epsilon=1e-6*u"m",
    tr_seed=nothing,
) where {T<:Real}
    # Compute detector properties if not provided (inefficient for repeated calls)
    if isnothing(detector_triangles)
        detector_triangles = topography[detector_region]
    end
    if isnothing(detector_normals)
        @warn "Computing normals on-the-fly. Use precompute_detector_properties() for better performance." maxlog=1
        detector_normals = normal.(detector_triangles)
    end
    if isnothing(detector_bvh)
        @warn "Computing BVH on-the-fly. Use precompute_detector_properties() for better performance." maxlog=1
        detector_bvh = BVHTree(detector_triangles)
    end
    if isnothing(detector_areas)
        @warn "Computing areas on-the-fly. Use precompute_detector_properties() for better performance." maxlog=1
        detector_areas = area.(detector_triangles)
    end

    return _inject_neutrino_event_impl(
        pdg, prem, bvh, cs, detector_region, as, pl,
        detector_triangles, detector_normals, detector_bvh, detector_areas,
        epsilon, tr_seed
    )
end

"""
    inject_neutrino_event(
        pdg::Int,
        prem,
        bvh::BVHTree{T},
        cs::CoordinateSystem{T},
        detector_region,
        as::UniformAngularSampler,
        pl::UnitfulPowerLawSampler,
        detector_props::DetectorProperties{T};
        epsilon=1e-6*u"m",
        tr_seed=nothing
    ) where {T<:Real}

Simulates injection using pre-computed detector properties.

This is the recommended method for batch injection: detector geometry
(triangles, normals, BVH, areas) is built once via [`precompute_detector_properties`](@ref)
and reused across events.

# Example
```julia
detector_props = precompute_detector_properties(topography, detector_region)

for i in 1:n_events
    result = inject_neutrino_event(pdg, prem, bvh, cs, detector_region, as, pl, detector_props)
end
```
"""
function inject_neutrino_event(
    pdg::Int,
    prem,
    bvh::BVHTree{T},
    cs::CoordinateSystem{T},
    detector_region,
    as::UniformAngularSampler,
    pl::UnitfulPowerLawSampler,
    detector_props::DetectorProperties{T};
    epsilon=1e-6*u"m",
    tr_seed=nothing,
) where {T<:Real}
    return _inject_neutrino_event_impl(
        pdg, prem, bvh, cs, detector_region, as, pl,
        detector_props.triangles, detector_props.normals,
        detector_props.bvh, detector_props.areas,
        epsilon, tr_seed
    )
end

"""
    inject_cosmicray_event(
        pdg::Int,
        cs::CoordinateSystem{T},
        as::UniformAngularSampler,
        pl::UnitfulPowerLawSampler,
        detector_props::DetectorProperties{T};
        altitude::Quantity=112.0u"km",
        epsilon=1e-6*u"m"
    ) where {T<:Real}

Simulates the injection of a downgoing cosmic-ray primary of the given
`pdg` (e.g. `2212` for a proton, `1000080160` for an O-16 nucleus — any
code defined in the `ParticleType` enum).

Unlike neutrino injection, this skips TauRunner/PROPOSAL and directly produces
a primary particle suitable for CORSIKA shower simulation. The primary starts at
the specified altitude above the detector, traveling downward along the sampled
direction.

# Steps
1. Samples a direction using the angular sampler.
2. Samples a point on the detector surface using `sample_detector_point`.
3. Traces back along the trajectory to find the starting position at the given altitude.
4. Samples energy from the power-law sampler.

# Arguments
- `pdg::Int`: PDG code of the cosmic-ray primary. Must be a value defined
  in the `ParticleType` enum (e.g. `2212` proton, `1000260560` Fe-56).
- `cs::CoordinateSystem{T}`: ECEF-anchored coordinate system.
- `as::UniformAngularSampler`: Sampler for the angular distribution.
- `pl::UnitfulPowerLawSampler`: Sampler for the energy distribution.
- `detector_props::DetectorProperties{T}`: Pre-computed detector properties.
- `altitude::Quantity`: Starting altitude for the primary (default: 112 km).
- `epsilon`: Small offset to avoid self-intersections (default: 1e-6 m).

# Returns
- `(initial_primary::Particle, final_primary::Particle, point)`:
  `initial_primary` is at the detector surface point (before backtracing),
  `final_primary` is at the specified altitude (after backtracing, ready for CORSIKA),
  `point` is the `SurfaceCRPoint` phase-space coordinate.
  If no visible triangles exist, both particles have `NaN` energy and `point` is `nothing`.
"""
function inject_cosmicray_event(
    pdg::Int,
    cs::CoordinateSystem{T},
    as::UniformAngularSampler,
    pl::UnitfulPowerLawSampler,
    detector_props::DetectorProperties{T};
    altitude::Quantity=112.0u"km",
    epsilon=1e-6*u"m",
) where {T<:Real}
    d = rand(as, cs)

    # Same detector point sampling as neutrino
    p, visible_areas = sample_detector_point(
        detector_props.triangles, detector_props.normals, detector_props.areas,
        detector_props.bvh, d, cs, epsilon
    )
    if isnothing(p)
        coord = Coordinate([NaN, NaN, NaN].*u"m", cs)
        dir = Direction([NaN, NaN, NaN], cs)
        nan_particle = Particle(INJECTION_NO_VISIBLE_TRIANGLES, ParticleType(pdg), NaN*u"GeV", coord, dir)
        return nan_particle, nan_particle, nothing
    end

    # Trace back along trajectory to reach the specified altitude above the curved Earth's
    # surface. For nearly horizontal directions, the flat-Earth approximation (z = altitude)
    # fails because the injection point can be thousands of km from the detector, where
    # Earth's curvature significantly changes the true altitude. Instead, solve for the
    # parameter t such that the ECEF distance from Earth's center equals R_earth + altitude.
    revd = reverse(d)
    alt_m = uconvert(u"m", altitude)

    # Convert detector surface point and reversed direction to ECEF
    ecef_p = convert(ecefcoordinates, p)
    ecef_revd = convert(ecefcoordinates, revd)
    a = ecef_p.point       # ECEF position (meters)
    b = ecef_revd.point    # ECEF direction (unitless)

    # Earth radius from the detector CS origin
    rearth = sqrt(cs.origin[1]^2 + cs.origin[2]^2 + cs.origin[3]^2)
    target_r = rearth + alt_m

    # Solve ||a + b*t||^2 = target_r^2
    # => t^2 + 2(a·b)t + (||a||^2 - target_r^2) = 0
    a_dot_b = a[1]*b[1] + a[2]*b[2] + a[3]*b[3]
    a_sq = a[1]^2 + a[2]^2 + a[3]^2
    discriminant = a_dot_b^2 - a_sq + target_r^2
    t = -a_dot_b + sqrt(discriminant)

    primary_position = Coordinate(p.point + revd.point * t, cs)

    energy = rand(pl)
    primary_type = ParticleType(pdg)
    initial_primary = Particle(primary_type, energy, p, d)
    final_primary = Particle(primary_type, energy, primary_position, d)

    theta, phi = cart_to_sph(d)
    point = SurfaceCRPoint(energy, theta, phi, sum(visible_areas))

    return initial_primary, final_primary, point
end

"""
    _setup_injection(frames, config, prefix, fname) -> (g_frame, m_frame, q_frames)

Shared frame-setup step for all injection backends. Creates and appends one new
M frame (with `config` snapshotted under `prefix`) and `config["nevent"]` Q
frames to `frames`, wiring parent pointers for the latest G, C, and D frames.

`fname` is the calling function's name, used only in the "nevent missing" error
message. Returns `(g_frame, m_frame, q_frames)`.
"""
function _setup_injection(frames::TamboFrames, config::Dict, prefix::String, fname::String)
    haskey(config, "nevent") || error("$fname config must contain \"nevent\"")
    g_frame = _get_last_frame(frames, 'G')
    m_parents = Dict{Char,Frame}('G' => g_frame)
    for s in ('C', 'D')
        f = _get_last_frame(frames, s; required=false)
        f !== nothing && (m_parents[s] = f)
    end
    config_with_hash = merge(config, Dict("geometry_hash" => UInt(g_frame["geometry_hash"])))
    m_frame = Frame('M', Dict{String,Any}(prefix => config_with_hash), m_parents)
    _stamp_provenance!(m_frame, prefix)
    push!(frames, m_frame)
    q_parents = Dict{Char,Frame}('M' => m_frame)
    for s in ('G', 'C', 'D')
        haskey(m_parents, s) && (q_parents[s] = m_parents[s])
    end
    q_frames = Frame[]
    for idx in 1:config["nevent"]
        q_frame = Frame('Q', Dict{String,Any}(), q_parents)
        q_frame["event_id"] = idx
        push!(q_frames, q_frame)
    end
    append!(frames, q_frames)
    return g_frame, m_frame, q_frames
end

const _INJECTION_COMMON_KEYS = (
    "strategy", "nevent", "seed", "gamma", "emin", "emax",
    "thetamin", "thetamax", "phimin", "phimax",
)

"""
    INJECTION_CONFIG_KEYS

The keys `[injection]` may hold, by `strategy`. Every strategy reads
`strategy`, `nevent`, `seed`, the power law (`gamma`, `emin`, `emax`) and the
angular ranges; the neutrino strategies add `pdg`, and `CosmicRayInjection`
adds `pdg` or `A` and `Z`, and `altitude`. A key that only another strategy
reads gets a warning too: it is ignored. The neutrino strategies also accept
`xs_location`, which they ignore with a warning: injection takes its cross
sections from TauRunner.
"""
const INJECTION_CONFIG_KEYS = Dict(
    "NeutrinoInjection"     => (_INJECTION_COMMON_KEYS..., "pdg", "xs_location"),
    "MuonNeutrinoInjection" => (_INJECTION_COMMON_KEYS..., "pdg", "xs_location"),
    "CosmicRayInjection"    => (_INJECTION_COMMON_KEYS..., "pdg", "A", "Z", "altitude"),
)

"""
    check_injection_config(config::AbstractDict, strategy::AbstractString) -> nothing

Warn about every key of the `[injection]` table `config` that `strategy` does
not read (see [`INJECTION_CONFIG_KEYS`](@ref)); those keys are ignored, and
become an error in TamboSim 2.0. An unknown `strategy` is an error. The
injection backends call it before doing anything else.
"""
function check_injection_config(config::AbstractDict, strategy::AbstractString)
    haskey(INJECTION_CONFIG_KEYS, strategy) || error(
        "[injection] has unknown strategy $(repr(strategy)); expected one of ",
        join(repr.(sort!(collect(keys(INJECTION_CONFIG_KEYS)))), ", "), ".")
    _check_config_keys("[injection] (strategy $(repr(strategy)))", config,
                       INJECTION_CONFIG_KEYS[strategy])
end

"""
    inject!(frames::TamboFrames, config::Dict; prefix::String="injection")

Unified injection entrypoint. Reads `config["strategy"]` and dispatches
to the matching backend:

- `"NeutrinoInjection"`       → [`inject_neutrinos!`](@ref)
- `"MuonNeutrinoInjection"`   → [`inject_neutrinos!`](@ref) (same physics; routes muon to CORSIKA directly)
- `"CosmicRayInjection"`      → [`inject_cosmicrays!`](@ref)

Errors loudly if `strategy` is missing or not recognized, and warns about any
key the strategy does not read ([`check_injection_config`](@ref)). The
backends remain callable directly for tests and power users.
"""
function inject!(
    frames::TamboFrames,
    config::Dict;
    prefix::String="injection"
)
    haskey(config, "strategy") || error(
        "inject!: injection config is missing required `strategy` field. " *
        "Set it to one of \"NeutrinoInjection\", \"MuonNeutrinoInjection\", or \"CosmicRayInjection\"."
    )
    strategy = config["strategy"]
    if strategy == "NeutrinoInjection" || strategy == "MuonNeutrinoInjection"
        return inject_neutrinos!(frames, config; prefix=prefix)
    elseif strategy == "CosmicRayInjection"
        return inject_cosmicrays!(frames, config; prefix=prefix)
    else
        error(
            "inject!: unknown strategy \"$strategy\". " *
            "Expected \"NeutrinoInjection\", \"MuonNeutrinoInjection\", or \"CosmicRayInjection\"."
        )
    end
end

"""
    inject_neutrinos!(frames::TamboFrames, config::Dict; prefix::String="injection")

Inject neutrino primaries into a TamboFrames container. Mutates `frames`
in place by:

1. Appending one new M frame, with the parsed `config` snapshotted on it
   under `prefix` (default `"injection"`) for provenance.
2. Appending `config["nevent"]` empty Q frames, each tagged with a
   sequential `event_id` and parented to the new M frame.
3. For every Q frame, sampling a primary `(energy, direction)` from
   `config`'s power-law and angular ranges, tracing it through the
   geometry, and writing the resulting injection states and a
   `PhaseSpacePoint` back onto the frame:

   - `<prefix>_initial_state`          — the hypothetical primary at the
     Earth entry point with source-spectrum energy. Position is the
     outermost intersection of the backward ray with the terrain or
     PREM sphere; energy is a draw from the source power law. For an event
     without a `phase_space_point`, its `id` is the outcome code saying why
     (the `INJECTION_*` constants at the top of `src/injection/inject.jl`).
   - `<prefix>_taurunner_output_state` — the through-Earth propagation's
     output (the key keeps its historical name): the neutrino at its stop, or
     the charged lepton that reached its box.
   - `<prefix>_final_state`            — the charged lepton the event hands on:
     the one made at the forced CC vertex, or the one that reached its box.
     Omitted when there is none.
   - `phase_space_point`               — per-event phase-space coordinates
     consumed downstream by `oneweight` / `oneweights`.

# Arguments
- `frames::TamboFrames`: the container to mutate. Must already contain G,
  C, and D frames (typically loaded from a GCD bundle).
- `config::Dict`: parsed `[injection]` TOML table. Must contain `"nevent"`;
  consults `"pdg"`, `"emin"`, `"emax"`, `"gamma"`, `"thetamin/max"`,
  `"phimin/max"`, and `"seed"` (RNG seed). `"xs_location"` is ignored with a
  warning; so is any other key but `"strategy"`
  ([`check_injection_config`](@ref)).

# Keyword arguments
- `prefix::String`: namespace under which states and the config snapshot
  are stored. Default `"injection"`.
"""
function inject_neutrinos!(
    frames::TamboFrames,
    config::Dict;
    prefix::String="injection"
)
    # Both neutrino strategies read the same keys; name the config's own in warnings.
    strategy = get(config, "strategy", "NeutrinoInjection")
    check_injection_config(config, strategy == "MuonNeutrinoInjection" ? strategy :
                                   "NeutrinoInjection")
    # Each strategy hands its final lepton on in its own way: NeutrinoInjection sends
    # the τ's decay products to CORSIKA, MuonNeutrinoInjection the muon itself.
    flavor = strategy == "MuonNeutrinoInjection" ? 14 : 16
    abs(Int(config["pdg"])) == flavor || error(
        "inject_neutrinos!: strategy $(repr(strategy)) injects pdg ±$flavor, not $(config["pdg"]). " *
        "Use \"NeutrinoInjection\" for ν_τ (±16) or \"MuonNeutrinoInjection\" for ν_μ (±14); " *
        "no strategy injects ν_e yet.")
    haskey(config, "xs_location") && @warn "inject_neutrinos!: ignoring `xs_location`; " *
        "neutrino injection takes its cross sections from TauRunner. Remove it from the config."
    if haskey(config, "emax")       # a missing key is reported where it is read
        E_max = _forced_energy_range()[2]              # 1e12 GeV up to rounding
        emax = config["emax"] * u"GeV"
        emax <= E_max || emax ≈ E_max || error(
            "inject_neutrinos!: emax = $(config["emax"]) GeV is above TauRunner's differential " *
            "cross-section table (up to $E_max), where no interaction can be forced.")
    end
    g_frame, m_frame, q_frames = _setup_injection(frames, config, prefix, "inject_neutrinos!")
    d_frame = m_frame.d_frame

    # Injection requires TauRunner and PROPOSAL to be initialized (checked once here
    # rather than per event). tr_init runs at package load. Neutrino injection has
    # always needed PROPOSAL (main ran it inside TauRunner); a caller that hasn't
    # called init_proposal gets the defaults here, as main's injection did, and a
    # later init_proposal(config["proposal"]) still replaces them.
    _tr_initialized[] || error("inject_neutrinos!: TauRunner not initialized")
    if !is_proposal_available()
        @info "inject_neutrinos!: PROPOSAL not initialized; calling init_proposal with defaults"
        init_proposal(Dict{String,Any}())
    end
    is_proposal_available() ||
        error("inject_neutrinos!: PROPOSAL library not available; neutrino injection needs it")
    # The τ and μ transport takes its cuts and cross sections from the last init_proposal.
    ecut, vcut, cont = _config_cuts[]
    xs = join(("$k: " * join(("$kk=$vv" for (kk, vv) in sort(collect(v); by = first)), ", ")
               for (k, v) in sort(collect(_init_cross_sections[]); by = first)), "; ")
    @info "inject_neutrinos!: PROPOSAL cross sections $xs; cuts ecut=$ecut, vcut=$vcut, " *
          "continuous=$cont (deep leg: ecut=$(_DEEP_ECUT), vcut=$(_DEEP_VCUT))"
    reset_propagation_anomalies!()

    prem            = g_frame["prem"]
    bvh             = g_frame["bvh"]
    cs              = g_frame["cs"]
    topography      = g_frame["topography"]
    detector_region = d_frame["detector_region"]
    detector_bvh    = d_frame["detector_bvh"]

    pl = UnitfulPowerLawSampler(
        config["gamma"],
        config["emin"] * u"GeV",
        config["emax"] * u"GeV"
    )
    as = UniformAngularSampler(
        deg2rad(config["thetamin"]),
        deg2rad(config["thetamax"]),
        deg2rad(config["phimin"]),
        deg2rad(config["phimax"]),
    )
    detector_triangles = detector_bvh.triangles
    detector_areas  = area.(detector_triangles)
    detector_normals = normal.(detector_triangles)
    Random.seed!(config["seed"])

    @llama_showprogress "Injecting" for frame in q_frames
        tr_seed = rand(UInt32)
        istate, cstate, fstate, point = inject_neutrino_event(
            config["pdg"],
            prem, bvh, cs, detector_region, topography,
            as, pl;
            detector_areas=detector_areas,
            detector_normals=detector_normals,
            detector_bvh=detector_bvh,
            tr_seed=tr_seed,
        )
        frame["$(prefix)_initial_state"] = istate
        if !isnan(cstate.energy)
            frame["$(prefix)_taurunner_output_state"] = cstate
        end
        if !isnan(fstate.energy)
            frame["$(prefix)_final_state"] = fstate
        end
        point === nothing || (frame["phase_space_point"] = point)
    end

    anomalies = propagation_anomalies()
    isempty(anomalies) ||
        @warn "inject_neutrinos!: some chains ended in a rare corner of the transport " *
              "(see `propagation_anomalies`)" anomalies
end

"""
    _resolve_primary_pdg(config::Dict) -> Int

Resolve the cosmic-ray primary PDG code from an injection config. Accepts
either an explicit `"pdg"` key, or an `"A"`/`"Z"` pair converted via
[`nucleus_pdg`](@ref). Exactly one form must be present — supplying both,
neither, or only one of `A`/`Z` is an error.
"""
function _resolve_primary_pdg(config::Dict)
    has_pdg = haskey(config, "pdg")
    has_A   = haskey(config, "A")
    has_Z   = haskey(config, "Z")
    if has_pdg && (has_A || has_Z)
        error("inject_cosmicrays!: config specifies both `pdg` and `A`/`Z` — " *
              "use one form, not both.")
    elseif has_pdg
        return Int(config["pdg"])
    elseif has_A && has_Z
        return nucleus_pdg(Int(config["A"]), Int(config["Z"]))
    else
        error("inject_cosmicrays!: config must specify either `pdg`, or both " *
              "`A` and `Z` (mass and atomic number).")
    end
end

"""
    inject_cosmicrays!(frames::TamboFrames, config::Dict; prefix::String="injection")

Inject downgoing cosmic-ray primaries onto the detector surface. The
primary species is resolved by [`_resolve_primary_pdg`](@ref): give either
`config["pdg"]` (e.g. `2212` proton, `1000080160` O-16 — any code in the
`ParticleType` enum), or a `config["A"]`/`config["Z"]` pair for a nucleus.
The resolved code is canonicalized into the M-frame config snapshot so
`build_phase_space` / `oneweight` always see an explicit `pdg`. Mutates
`frames` by appending one new M frame (with `config` snapshotted under
`prefix` for provenance) and `config["nevent"]` Q frames. Each Q frame
carries:

- `<prefix>_initial_state` — primary backtraced to `config["altitude"]` above
  Earth, ready for CORSIKA injection
- `phase_space_point::SurfaceCRPoint` — surface-injection phase-space
  coordinates consumed downstream by `oneweight` / `oneweights`.

Q frames where the angular sampler hit no visible detector triangles are
silently skipped and have none of the above keys written.

Unlike [`inject!`](@ref), this does not force a CC interaction — every
sampled primary produces a shower at its sampled position by construction,
so the close- and final-state-of-the-CC-vertex machinery is not needed.

# Arguments
- `frames::TamboFrames`: container to mutate; must already contain G, C, D.
- `config::Dict`: parsed config table. Must contain `"nevent"`, and
  either `"pdg"` or both `"A"` and `"Z"` (mass and atomic number). A key
  `CosmicRayInjection` does not read is ignored with a warning
  ([`check_injection_config`](@ref)).

# Keyword arguments
- `prefix::String`: namespace for the config snapshot and per-Q-frame
  state keys. Default `"injection"`.
"""
function inject_cosmicrays!(
    frames::TamboFrames,
    config::Dict;
    prefix::String="injection"
)
    check_injection_config(config, "CosmicRayInjection")
    pdg = _resolve_primary_pdg(config)
    abs(pdg) in (12, 14, 16) && error(
        "inject_cosmicrays!: pdg=$pdg is a neutrino. Use strategy " *
        "\"NeutrinoInjection\" or \"MuonNeutrinoInjection\" instead."
    )
    # Canonicalize `pdg` and `altitude` onto the config before snapshotting, so
    # the M-frame snapshot (and thus build_phase_space / oneweight / any flux
    # lookup) always sees explicit values — even for A/Z configs or when
    # `altitude` is left at its default. The resolved altitude is needed to
    # weight injected showers against an altitude-dependent flux.
    config = merge(config, Dict{String,Any}(
        "pdg"      => pdg,
        "altitude" => get(config, "altitude", 112.0),
    ))
    g_frame, m_frame, q_frames = _setup_injection(frames, config, prefix, "inject_cosmicrays!")
    d_frame = m_frame.d_frame

    cs              = g_frame["cs"]
    topography      = g_frame["topography"]
    detector_region = d_frame["detector_region"]

    pl = UnitfulPowerLawSampler(
        config["gamma"],
        config["emin"] * u"GeV",
        config["emax"] * u"GeV"
    )
    as = UniformAngularSampler(
        deg2rad(config["thetamin"]),
        deg2rad(config["thetamax"]),
        deg2rad(config["phimin"]),
        deg2rad(config["phimax"]),
    )
    altitude = config["altitude"] * u"km"  # canonicalized above; default already resolved
    detector_props = precompute_detector_properties(topography, detector_region)
    Random.seed!(config["seed"])

    @llama_showprogress "Injecting cosmic rays" for frame in q_frames
        initial_primary, final_primary, point = inject_cosmicray_event(
            pdg, cs, as, pl, detector_props;
            altitude=altitude,
        )
        if !isnan(initial_primary.energy)
            frame["$(prefix)_initial_state"] = final_primary
            point === nothing || (frame["phase_space_point"] = point)
        end
    end
end
