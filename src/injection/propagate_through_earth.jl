"""
Through-Earth propagation for neutrino injection.

A stack-based propagation loop that uses TauRunner's neutrino primitives
(column-depth stepping, interactions) and PROPOSAL's charged-lepton transport.

Vocabulary used throughout injection:
  - END: the detector-side end of the track, `first(intersections)`. Distances and
    column depths are measured back from it.
  - box: how far a charged lepton reaches toward END. The τ box is a length (the
    decay length that all but `TAU_BOX_SURVIVAL` of τ fall short of), the μ box a
    column depth (the muon's range in rock). A lepton inside its box is a final state.
  - stop: where a neutrino is no longer transported and is handed to the forced
    interaction ([`_neutrino_stop`](@ref)).
  - forced region: the rest of the track, from the stop to END, where
    `force_interaction_vertex` places the vertex.

Coordinate spine: geometric distance along the actual backward-traced ray,
measured from the true END (`first(intersections)`, the detector-side point).
The neutrino's column depth uses the PREM density per Earth shell
(`compute_density_prem`) in rock and the nominal density in air; the charged
lepton's transport comes from `_run_proposal_segments` (PREM shell density in
rock, nominal density in air). END is computed once by the caller and threaded
to every function so all stopping/vertex logic references the same point.
"""

# Needed at load time: `TR.Particle` appears in a method signature below, and
# this file is included before julia_interfaces/taurunner.jl (which also imports TR).
import TauRunner as TR

# TauRunner works in natural units (powers of eV); these bring its numbers into Unitful.
_tr_column_depth(x) = x / (TR.units.gr / TR.units.cm^2) * u"g/cm^2"
_tr_area(x) = x / TR.units.cm^2 * u"cm^2"
_tr_energy(x) = x / TR.units.GeV * u"GeV"

# =============================================================================
# Anomaly accounting
#
# Some chains end in a state we cannot turn into a final particle. These are rare
# corners of the transport, not bugs, so raising (which stops the whole run: see
# `_inject_neutrino_event_impl`) would be too strong. Cull and count them instead,
# so the rate is inspectable and a rare corner cannot masquerade as a clean run.
# =============================================================================

const _propagation_anomalies = Dict{Symbol,Int}()

_note_anomaly!(kind::Symbol) =
    (_propagation_anomalies[kind] = get(_propagation_anomalies, kind, 0) + 1; nothing)

"""
    propagation_anomalies() -> Dict{Symbol,Int}

Counts of through-Earth chains dropped for a reason other than ordinary
absorption, by kind, since the last `reset_propagation_anomalies!`. A healthy run
leaves this empty; a nonzero `:segments_exhausted` points at geometry
inconsistency between the injection trace and the per-lepton forward trace.
"""
propagation_anomalies() = copy(_propagation_anomalies)

"""
    reset_propagation_anomalies!()

Zero the [`propagation_anomalies`](@ref) counters.
"""
reset_propagation_anomalies!() = (empty!(_propagation_anomalies); nothing)

# =============================================================================
# Lepton boxes
# =============================================================================

"The charged lepton a neutrino of type `pdg` makes in a CC interaction."
_charged_partner(pdg) = (p = Int(pdg); ParticleType(p > 0 ? p - 1 : p + 1))

"""
    TAU_BOX_SURVIVAL = 1e-3

The τ box is the decay length within which all but this fraction of τ have decayed.
"""
const TAU_BOX_SURVIVAL = 1e-3

"τ box of a τ (`tau`, ±15) of energy `E`: a length."
_tau_box(tau::ParticleType, E) = particle_vacuum_range(tau, E, TAU_BOX_SURVIVAL)

"μ box of a muon (`mu`, ±13) of energy `E`: its range in rock, a column depth."
_muon_box(mu::ParticleType, E) = uconvert(u"g/cm^2", particle_rock_range(mu, E))

"""
    _lepton_box_length(lepton::Particle) -> Quantity{length}

The box of a τ or muon as a length back from END: the τ box, or the μ box at
`ROCK_DENSITY`. Errors for other particles.
"""
function _lepton_box_length(lepton::Particle)
    a = abs(Int(lepton.pdg))
    a == 15 && return _tau_box(lepton.pdg, lepton.energy)
    a == 13 && return uconvert(u"m", _muon_box(lepton.pdg, lepton.energy) / ROCK_DENSITY)
    error("_lepton_box_length: no box for $(lepton.pdg); expected a τ or a muon")
end

# =============================================================================
# Column-depth profile along the ray (neutrino attenuation, PREM densities)
# =============================================================================

"""
    _tr_earth_frame(earth, prem) -> (center, R_m)

Center of the geometry's spheres `prem` and the radius of TauRunner's Earth `earth`
in meters, by which a radius is divided before TauRunner evaluates its density
there. Errors unless the outer sphere of `prem` is TauRunner's outer surface, so
that both describe the same Earth.
"""
function _tr_earth_frame(earth, prem)
    R = TR.radius(earth) / TR.units.meter * u"m"
    outer = maximum(s.radius for s in prem)
    abs(outer - R) <= 1.0u"m" || error(
        "The geometry's outer sphere is at $(uconvert(u"km", outer)), TauRunner's Earth at " *
        "$(uconvert(u"km", R)): rebuild the geometry with PREM radii up to 6371 km.")
    return prem[1].center, ustrip(u"m", R)
end

"""
    compute_density_prem(intersections, earth, prem) -> Vector{density}

Per-segment PREM density (g/cm³) along the intersection list. Segment `k`
(between `intersections[k-1]` and `intersections[k]`, k ≥ 2) gets the PREM
density evaluated at its midpoint radius via TauRunner's `get_density`. Element
1 is a zero placeholder (the detector-point-to-END stub carries no medium).
"""
function compute_density_prem(intersections, earth, prem)
    center, R_earth_m = _tr_earth_frame(earth, prem)
    N = length(intersections)
    ρ = Vector{typeof(1.0u"g/cm^3")}(undef, N)
    ρ[1] = 0.0u"g/cm^3"
    for k in 2:N
        mid = 0.5 .* (intersections[k-1].point.point .+ intersections[k].point.point)
        r_phys_m = ustrip(u"m", norm(mid - center.point))
        r_norm = clamp(r_phys_m / R_earth_m, 0.0, 1.0)
        ρ[k] = (TR.get_density(earth, r_norm) / TR.units.DENSITY_CONV) * u"g/cm^3"
    end
    return ρ
end

"""
    _ColumnDepthProfile

Piecewise-linear column-depth vs geometric-distance profile along the ray,
both measured from END (`intersections[1]`). `e_bkpt[k]` is the geometric
distance from END to `intersections[k]`; `Xcd[k]` the column depth from END to
`intersections[k]`; `ρ[k]` the density of the segment ending at `intersections[k]`.
"""
struct _ColumnDepthProfile
    e_bkpt::Vector{typeof(1.0u"m")}
    Xcd::Vector{typeof(1.0u"g/cm^2")}
    ρ::Vector{typeof(1.0u"g/cm^3")}
    L_track::typeof(1.0u"m")
    Xcd_total::typeof(1.0u"g/cm^2")
end

function _build_column_depth_profile(intersections, earth, prem, revd)
    N = length(intersections)
    ρ = compute_density_prem(intersections, earth, prem)
    # PREM has no air: segments that `compute_density` reads as air (a valley
    # between two ridges crossed by the ray) get the air density, as in
    # `_run_proposal_segments` for the charged lepton.
    rock_or_air = compute_density(intersections, revd)
    for k in 2:N
        if rock_or_air[k] == AIR_DENSITY
            ρ[k] = AIR_DENSITY
        end
    end
    end_dist = intersections[1].distance
    e_bkpt = [uconvert(u"m", intersections[k].distance - end_dist) for k in 1:N]
    Xcd = Vector{typeof(1.0u"g/cm^2")}(undef, N)
    Xcd[1] = 0.0u"g/cm^2"
    for k in 2:N
        seg = e_bkpt[k] - e_bkpt[k-1]
        Xcd[k] = Xcd[k-1] + uconvert(u"g/cm^2", ρ[k] * seg)
    end
    return _ColumnDepthProfile(e_bkpt, Xcd, ρ, e_bkpt[N], Xcd[N])
end

"Geometric distance from END corresponding to column depth `Xrem` (from END)."
function _e_of_Xcd(prof::_ColumnDepthProfile, Xrem)
    isfinite(ustrip(Xrem)) || error("_e_of_Xcd: column depth $Xrem is not finite")
    Xrem <= 0.0u"g/cm^2" && return 0.0u"m"
    Xrem >= prof.Xcd_total && return prof.L_track
    k = searchsortedfirst(prof.Xcd, Xrem)          # first k with Xcd[k] >= Xrem
    return prof.e_bkpt[k-1] + uconvert(u"m", (Xrem - prof.Xcd[k-1]) / prof.ρ[k])
end

"Column depth from END corresponding to geometric distance `e` (from END)."
function _Xcd_of_e(prof::_ColumnDepthProfile, e)
    isfinite(ustrip(e)) || error("_Xcd_of_e: distance $e is not finite")
    e <= 0.0u"m" && return 0.0u"g/cm^2"
    e >= prof.L_track && return prof.Xcd_total
    k = searchsortedfirst(prof.e_bkpt, e)
    return prof.Xcd[k-1] + uconvert(u"g/cm^2", prof.ρ[k] * (e - prof.e_bkpt[k-1]))
end

"Geometric distance from END to a point on the ray."
_dist_from_end(end_point, pos) = norm((pos - end_point).point)

_is_neutrino(pdg) = abs(Int(pdg)) in (12, 14, 16)

"""
    _regenerated_tau_neutrino(tau, rng) -> Particle

The ν_τ (ν̄_τ for a τ⁺) that `tau`, at its decay point and with its energy there,
hands on: same position, direction and time, energy z·E_τ with z drawn from
TauRunner's τ-decay spectrum for a polarized τ (`TR.Particles.sample_tau_decay_fraction`),
the one TauRunner regenerates with.

A τ⁻ made in a ν_τ CC is left-handed (P = −1), a τ⁺ from ν̄_τ right-handed, which
gives the same ν spectrum. PROPOSAL decays τ unpolarized: its ν_τ keeps ⟨z⟩ ≈ 0.31
of the τ energy instead of ≈ 0.39, so taking the ν_τ from PROPOSAL's decay
products made every regeneration about 20 % too soft. PROPOSAL still decides
where the τ decays and how much energy it has left.
"""
function _regenerated_tau_neutrino(tau::Particle, rng)
    z = TR.Particles.sample_tau_decay_fraction(rng)
    return Particle(ParticleType(sign(Int(tau.pdg)) * 16), z * tau.energy, tau.position, tau.direction, tau.time)
end

"""
    NU_TAU_STOP_MAX_LAMBDA_FRACTION = 1e-2

Farthest a ν_τ stops from END, as a fraction of its total interaction length at
its current energy (see [`_neutrino_stop`](@ref)).

The forced interaction gives the neutrino only its first interaction in the
forced region. Whatever would follow an NC, or a ν_τ regenerated by a τ decay,
inside it is lost: about (σ_NC/σ_tot) · X/(2λ) of the region's yield, plus the
regeneration. The τ box grows linearly with energy: at 1 EeV it is 338 km
against λ ≈ 410 km of rock, and the forced rate of exiting τ came out at 0.83 of
TauRunner's. Capped at λ/100 it is 0.97, the same as unforced transport. Below
~40 PeV the τ box is the shorter one, so the cap does not bind.

The μ box (the muon's rock range, ≤ 25 km up to 1 EeV, ≤ 6 % of λ) grows only
logarithmically, so its loss stays below ~1 % and ν_μ are not capped.
"""
const NU_TAU_STOP_MAX_LAMBDA_FRACTION = 1e-2

"Where a ν_e stops, as a fraction of its total interaction length (its CC electron is not transported)."
const NU_E_STOP_LAMBDA_FRACTION = 1e-3

"Total (CC + NC) interaction length of a TauRunner neutrino, as a column depth."
_interaction_column_depth(tr_p::TR.Particle) = _tr_column_depth(TR.get_total_interaction_depth(tr_p))

"""
    _neutrino_stop(p, tr_p, prof) -> Quantity{grammage}

The neutrino's stop: the column depth from END below which it is no longer
transported and is handed to `force_interaction_vertex`, which places its vertex
in the forced region from there to END.

  - ν_τ -> the τ box at the full neutrino energy (the largest τ box it can make),
    as a column depth along this ray, capped at `NU_TAU_STOP_MAX_LAMBDA_FRACTION`
    of the neutrino's interaction length (`tr_p`, at the same energy);
  - ν_μ -> the μ box at the full neutrino energy (the largest μ box it can make);
  - ν_e -> `NU_E_STOP_LAMBDA_FRACTION` of its interaction length.

The ν_τ and ν_μ stops are capped at the track.
"""
function _neutrino_stop(p::Particle, tr_p, prof)
    a = abs(Int(p.pdg))
    if a == 16
        tau_box = _Xcd_of_e(prof, _tau_box(_charged_partner(p.pdg), p.energy))
        return min(tau_box, NU_TAU_STOP_MAX_LAMBDA_FRACTION * _interaction_column_depth(tr_p), prof.Xcd_total)
    elseif a == 14
        return min(_muon_box(_charged_partner(p.pdg), p.energy), prof.Xcd_total)
    else
        return NU_E_STOP_LAMBDA_FRACTION * _interaction_column_depth(tr_p)
    end
end

# =============================================================================
# Per-particle macro-steps
# =============================================================================

"""
    _neutrino_macrostep(p, prof, end_point, revd, trxs, rng) -> (final, pushes)

Advance a neutrino by one macro-step: exit if already in the
box; else sample the column-depth step to the next interaction and either
advance to the box edge and exit (if it would enter the box first) or advance to
the interaction point and interact once (CC spawns a charged lepton, NC a
degraded neutrino). `final` is the close-state neutrino if it reached the box (or
a null `Particle` if absorbed), else `nothing`; `pushes` are follow-on particles.
"""
function _neutrino_macrostep(p::Particle{T}, prof, end_point, revd, trxs, rng) where {T}
    isfinite(ustrip(u"GeV", p.energy)) ||
        error("_neutrino_macrostep: neutrino (pdg $(Int(p.pdg))) has energy $(p.energy)")
    tr_p = TR.Particle(TR.ParticleType(Int(p.pdg)), ustrip(u"eV", p.energy), 0.0, trxs)
    e_p = _dist_from_end(end_point, p.position)
    Xrem = _Xcd_of_e(prof, e_p)
    stop = _neutrino_stop(p, tr_p, prof)

    # 1. already at or past its stop -> exit as neutrino
    Xrem <= stop && return (final = p, pushes = Particle{T}[])

    # 2. sample column-depth step to next interaction
    dX = _tr_column_depth(TR.get_proposed_depth_step(tr_p; rng = rng))
    if Xrem - dX <= stop
        # would reach its stop before interacting -> advance to the stop and exit
        e_edge = _e_of_Xcd(prof, stop)
        pos = e_edge * revd + end_point
        return (final = Particle(p.pdg, p.energy, pos, p.direction), pushes = Particle{T}[])
    end

    # 3. interaction at the sampled depth
    e_int = _e_of_Xcd(prof, Xrem - dX)
    pos = e_int * revd + end_point
    p_cc = TR.get_total_interaction_depth(tr_p) / TR.get_interaction_depth(tr_p, :CC)
    if rand(rng) <= p_cc
        TR.interact!(tr_p, :CC; rng = rng)
        # interact!(:CC) sets survived=false only for a ν_e CC: TauRunner marks the
        # electron partner dead (PROPOSAL absorbs electrons with no transport), so the
        # chain ends here with no final state.
        tr_p.survived || return (final = nothing, pushes = Particle{T}[])
        lepton = Particle(ParticleType(Int(tr_p.id)), _tr_energy(tr_p.energy), pos, p.direction)
        return (final = nothing, pushes = Particle{T}[lepton])
    else
        TR.interact!(tr_p, :NC; rng = rng)
        nu = Particle(p.pdg, _tr_energy(tr_p.energy), pos, p.direction)
        return (final = nothing, pushes = Particle{T}[nu])
    end
end

"""
    _charged_macrostep(p, end_point, prem, bvh, rng) -> (final, pushes)

Advance a charged lepton toward its box via bounded PROPOSAL transport. The box
edge is [`_lepton_box_length`](@ref) back from END. Exit if already in the box (the lepton is a final state); else propagate
to the box edge (`:reached_cap` → the lepton is a final state) or, if it decays en
route, a tau spawns its regenerated ν_τ (polarized decay, drawn with `rng`: see
[`_regenerated_tau_neutrino`](@ref)) while a muon is killed (the chain ends with no
final state). `:no_medium` and `:exited` are culls; the latter is counted in
[`propagation_anomalies`](@ref).
"""
function _charged_macrostep(p::Particle{T}, end_point, prem, bvh, rng) where {T}
    abspdg = abs(Int(p.pdg))
    box = _lepton_box_length(p)

    e_p = _dist_from_end(end_point, p.position)
    e_p <= box && return (final = p, pushes = Particle{T}[])   # already in its box

    max_dist = e_p - box                         # geometric distance to box edge
    _, _, _, final_state, stop_reason =
        _run_proposal_segments(p, prem, bvh; max_distance = max_dist, deep = true)

    if stop_reason == :decayed
        if abspdg == 15
            # `final_state` is the τ at its decay point, with its energy there.
            return (final = nothing, pushes = Particle{T}[_regenerated_tau_neutrino(final_state, rng)])
        else
            # A muon that decays before its box is killed; we do not keep its ν_μ.
            return (final = nothing, pushes = Particle{T}[])
        end
    elseif stop_reason == :reached_cap
        # Reached the box edge -> this lepton is a final state.
        return (final = final_state, pushes = Particle{T}[])
    elseif stop_reason == :no_medium
        # The lepton's forward ray crossed no medium (already in air/space): culled.
        return (final = nothing, pushes = Particle{T}[])
    elseif stop_reason == :at_rest
        # Made at or near rest (a CC with y ≈ 1; see `_near_rest`): it decays (τ) or
        # stops (μ) where it is, and its products (≲ 1 GeV) can't make anything the
        # detector sees, so the chain ends here. Counted, like the culls.
        _note_anomaly!(:lepton_at_rest)
        return (final = nothing, pushes = Particle{T}[])
    else
        # :exited — the box edge precedes the ray exit by construction, and
        # `_run_proposal_segments` already forgives a sub-metre shortfall, so
        # arriving here means the injection trace and this lepton's forward trace
        # genuinely disagree about the geometry. Cull and count; see the anomaly
        # accounting note at the top of this file for why this is not an error.
        _note_anomaly!(:segments_exhausted)
        return (final = nothing, pushes = Particle{T}[])
    end
end

# =============================================================================
# Driver
# =============================================================================

"""
    _seed_event_rng(seed) -> MersenneTwister

The random state of one injected event's propagation and forced interaction: a
`MersenneTwister(seed)` for every draw made on the Julia side, returned, and
PROPOSAL's RNG, a process-global singleton, seeded from the same `seed`.
Injection is single-threaded; if that changes, PROPOSAL's calls need a lock.
"""
function _seed_event_rng(seed)
    PP.set_random_seed(Int32(mod(seed, typemax(Int32))))
    return Random.MersenneTwister(seed)
end

"""
    propagate_through_the_earth!(particle, intersections, end_point, prem, bvh, rng) -> Vector{Particle}

Propagate an injected neutrino from the Earth-entry point through the Earth to
the detector-side box near `end_point`, returning the final states that reached
the box: each is a charged lepton if the neutrino converted (and its lepton
reached the box), or a neutrino if it reached the box uninteracted. A killed or
absorbed chain contributes no final state.

For the current leading chain this returns 0 or 1 final state; the caller
(`_inject_neutrino_event_impl`) owns the NeutrinoInjection contract of a single
`injection_final_state` and errors if more than one is returned. Reuses
TauRunner cross-section/interaction primitives for neutrino stepping and PROPOSAL
(via `_run_proposal_segments`) for charged-lepton transport, driven by an
explicit work stack: neutrino CC spawns a lepton, tau decay spawns a ν_τ
(regeneration). The stack supports future multi-product interactions (hadronic
showers, Glashow) that would return multiple final states.

Every draw is made with `rng`, and PROPOSAL's with its own RNG: seed both with
[`_seed_event_rng`](@ref) for a reproducible chain.
"""
function propagate_through_the_earth!(
    particle::Particle{T},
    intersections,
    end_point,
    prem,
    bvh::BVHTree{T},
    rng::AbstractRNG,
) where {T<:Real}

    earth = _tr_earth[]
    trxs = _tr_xs[]

    revd = reverse(particle.direction)
    prof = _build_column_depth_profile(intersections, earth, prem, revd)

    stack = Particle{T}[particle]
    finals = Particle{T}[]

    iters = 0
    while !isempty(stack)
        iters += 1
        if iters > 100_000
            p = stack[end]
            error("propagate_through_the_earth!: exceeded iteration limit (non-progressing chain). " *
                  "stack=$(length(stack)), finals=$(length(finals)), last: pdg=$(p.pdg), " *
                  "E=$(p.energy), dist_from_END=$(_dist_from_end(end_point, p.position))")
        end
        p = pop!(stack)
        result = _is_neutrino(p.pdg) ?
            _neutrino_macrostep(p, prof, end_point, revd, trxs, rng) :
            _charged_macrostep(p, end_point, prem, bvh, rng)

        result.final !== nothing && push!(finals, result.final)
        append!(stack, result.pushes)
    end

    return finals
end
