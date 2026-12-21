"""
Through-Earth propagation for neutrino injection.

A stack-based propagation loop that uses TauRunner's neutrino primitives
(column-depth stepping, interactions) and PROPOSAL's charged-lepton transport.

Vocabulary used throughout injection:
  - END: the detector-side end of the track, `first(intersections)`. Distances and
    column depths are measured back from it.
  - box: the stretch next to END inside which a charged lepton is close enough to
    count as a final state. The τ box is a length (the decay length that all but
    `TAU_BOX_SURVIVAL` of τ fall short of), the μ box a column depth (the muon's
    range in rock).
  - stop: where a neutrino is no longer transported and is handed to the forced
    interaction ([`_neutrino_stop`](@ref)).
  - forced region: the rest of the track, from the stop to END, where
    `force_interaction_vertex` places the vertex.

Coordinate spine: geometric distance along the actual backward-traced ray,
measured from the true END (`first(intersections)`, the detector-side point),
and the column depth over it, `_ColumnDepthProfile`. The profile, the forced
vertex and the charged leptons' transport take their media from
[`segment_media`](@ref). END and the profile are built once per event by the
caller and threaded to every function, so all stopping and vertex logic
references the same point and the same column depth.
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

Counts of through-Earth chains that ended in a rare corner of the transport, by
kind, since the last `reset_propagation_anomalies!`: `:lepton_at_rest` (coded
`INJECTION_ABSORBED`), and `:segments_exhausted` and `:no_medium` (coded
`INJECTION_TRACE_MISMATCH`). A healthy run leaves this empty; a nonzero
`:segments_exhausted` or `:no_medium` points at a disagreement about the geometry
between the neutrino's trace and a charged lepton's own trace.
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
    _lepton_box_length(lepton::Particle, prof) -> Quantity{length}

The box of a τ or muon as a length back from END: the τ box, or the μ box (a
column depth) where the profile `prof` reaches it. Errors for other particles.
"""
function _lepton_box_length(lepton::Particle, prof)
    a = abs(Int(lepton.pdg))
    a == 15 && return _tau_box(lepton.pdg, lepton.energy)
    a == 13 && return _e_of_Xcd(prof, _muon_box(lepton.pdg, lepton.energy))
    error("_lepton_box_length: no box for $(lepton.pdg); expected a τ or a muon")
end

# =============================================================================
# Column-depth profile along the ray
# =============================================================================

"""
    _ColumnDepthProfile

Piecewise-linear column-depth vs geometric-distance profile along the ray,
both measured from END (`intersections[1]`). `e_bkpt[k]` is the geometric
distance from END to `intersections[k]`; `Xcd[k]` the column depth from END to
`intersections[k]`; `ρ[k]` the density of the segment ending at `intersections[k]`
(`ρ[1] = 0`: nothing lies between END and itself).
"""
struct _ColumnDepthProfile
    e_bkpt::Vector{typeof(1.0u"m")}
    Xcd::Vector{typeof(1.0u"g/cm^2")}
    ρ::Vector{typeof(1.0u"g/cm^3")}
    L_track::typeof(1.0u"m")
    Xcd_total::typeof(1.0u"g/cm^2")
end

"""
    _build_column_depth_profile(intersections, prem, revd; earth = _tr_earth[]) -> _ColumnDepthProfile

The column-depth profile of the backward-traced ray `revd` through
`intersections`, from END outward, with the densities of [`segment_media`](@ref).
"""
function _build_column_depth_profile(intersections, prem, revd; earth = _tr_earth[])
    N = length(intersections)
    ρ = [m.density for m in segment_media(first(intersections).point, intersections, revd, prem; earth)]
    ρ[1] = 0.0u"g/cm^3"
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

"Density of the profile's segment at geometric distance `e` from END."
function _density_at(prof::_ColumnDepthProfile, e)
    k = clamp(searchsortedfirst(prof.e_bkpt, e), 2, length(prof.e_bkpt))
    return prof.ρ[k]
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

A stop at or beyond the Earth entry means the whole track is inside it: the
neutrino is handed on where it entered.
"""
function _neutrino_stop(p::Particle, tr_p, prof)
    a = abs(Int(p.pdg))
    if a == 16
        tau_box = _Xcd_of_e(prof, _tau_box(_charged_partner(p.pdg), p.energy))
        return min(tau_box, NU_TAU_STOP_MAX_LAMBDA_FRACTION * _interaction_column_depth(tr_p))
    elseif a == 14
        return _muon_box(_charged_partner(p.pdg), p.energy)
    else
        return NU_E_STOP_LAMBDA_FRACTION * _interaction_column_depth(tr_p)
    end
end

# =============================================================================
# Per-particle macro-steps
# =============================================================================

"""
    _neutrino_macrostep(p, prof, end_point, revd, trxs, rng) -> (final, pushes, ended)

Advance a neutrino by one macro-step. At or past its stop ([`_neutrino_stop`](@ref))
it is a final state as it stands. Otherwise draw the column depth to its next
interaction: if the stop comes first, move it to the stop, where it is a final
state; else move it to the interaction point and interact once (a CC hands on its
charged lepton, an NC the degraded neutrino, and a ν_e CC ends the chain).
`final` is the neutrino at its stop, or `nothing`; `pushes` are the follow-on
particles; `ended` is `INJECTION_ABSORBED` when a ν_e CC ends the chain, else 0.
"""
function _neutrino_macrostep(p::Particle{T}, prof, end_point, revd, trxs, rng) where {T}
    isfinite(ustrip(u"GeV", p.energy)) ||
        error("_neutrino_macrostep: neutrino (pdg $(Int(p.pdg))) has energy $(p.energy)")
    tr_p = TR.Particle(TR.ParticleType(Int(p.pdg)), ustrip(u"eV", p.energy), 0.0, trxs)
    e_p = _dist_from_end(end_point, p.position)
    Xrem = _Xcd_of_e(prof, e_p)
    stop = _neutrino_stop(p, tr_p, prof)

    # 1. already at or past its stop -> exit as neutrino
    Xrem <= stop && return (final = p, pushes = Particle{T}[], ended = 0)

    # 2. sample column-depth step to next interaction
    dX = _tr_column_depth(TR.get_proposed_depth_step(tr_p; rng = rng))
    if Xrem - dX <= stop
        # would reach its stop before interacting -> advance to the stop and exit
        e_edge = _e_of_Xcd(prof, stop)
        pos = e_edge * revd + end_point
        return (final = Particle(p.pdg, p.energy, pos, p.direction), pushes = Particle{T}[], ended = 0)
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
        tr_p.survived || return (final = nothing, pushes = Particle{T}[], ended = INJECTION_ABSORBED)
        lepton = Particle(ParticleType(Int(tr_p.id)), _tr_energy(tr_p.energy), pos, p.direction)
        return (final = nothing, pushes = Particle{T}[lepton], ended = 0)
    else
        TR.interact!(tr_p, :NC; rng = rng)
        nu = Particle(p.pdg, _tr_energy(tr_p.energy), pos, p.direction)
        return (final = nothing, pushes = Particle{T}[nu], ended = 0)
    end
end

"""
    _charged_macrostep(p, prof, end_point, prem, bvh, rng) -> (final, pushes, ended)

Advance a charged lepton toward its box via bounded PROPOSAL transport. The box
edge is [`_lepton_box_length`](@ref) back from END. Exit if already in the box (the
lepton is a final state); else propagate to the box edge (`:reached_cap` → the
lepton is a final state) or, if it decays en route, a tau spawns its regenerated
ν_τ (polarized decay, drawn with `rng`: see [`_regenerated_tau_neutrino`](@ref))
while a muon is absorbed.

`ended` is 0 unless the chain ends here with no final state: `INJECTION_ABSORBED`
for a muon that decays (in practice, one that stops) and for a lepton made at rest,
`INJECTION_TRACE_MISMATCH` when the lepton's own trace ends before its box
(`:exited`) or crosses nothing (`:no_medium`). The last three are counted in
[`propagation_anomalies`](@ref).
"""
function _charged_macrostep(p::Particle{T}, prof, end_point, prem, bvh, rng) where {T}
    abspdg = abs(Int(p.pdg))
    box = _lepton_box_length(p, prof)

    e_p = _dist_from_end(end_point, p.position)
    e_p <= box && return (final = p, pushes = Particle{T}[], ended = 0)   # already in its box

    max_dist = e_p - box                         # geometric distance to box edge
    _, _, _, final_state, stop_reason =
        _run_proposal_segments(p, prem, bvh; max_distance = max_dist, deep = true)

    if stop_reason == :decayed
        if abspdg == 15
            # `final_state` is the τ at its decay point, with its energy there.
            return (final = nothing, pushes = Particle{T}[_regenerated_tau_neutrino(final_state, rng)], ended = 0)
        else
            # A muon that decays before its box (in practice: stops, and decays at
            # rest) is absorbed; we do not keep its ν_μ.
            return (final = nothing, pushes = Particle{T}[], ended = INJECTION_ABSORBED)
        end
    elseif stop_reason == :reached_cap
        # Reached the box edge -> this lepton is a final state.
        return (final = final_state, pushes = Particle{T}[], ended = 0)
    elseif stop_reason == :no_medium
        # The lepton's own ray crosses nothing, although END lies ahead of it: its
        # trace and the neutrino's disagree about the geometry. Cull and count.
        _note_anomaly!(:no_medium)
        return (final = nothing, pushes = Particle{T}[], ended = INJECTION_TRACE_MISMATCH)
    elseif stop_reason == :at_rest
        # Made at or near rest (a CC with y ≈ 1; see `_near_rest`): it decays (τ) or
        # stops (μ) where it is, and its products (≲ 1 GeV) can't make anything the
        # detector sees, so the chain ends here. Counted, like the culls.
        _note_anomaly!(:lepton_at_rest)
        return (final = nothing, pushes = Particle{T}[], ended = INJECTION_ABSORBED)
    else
        # :exited — the box edge precedes the ray exit by construction, and
        # `_run_proposal_segments` already forgives a sub-metre shortfall, so
        # arriving here means the injection trace and this lepton's forward trace
        # genuinely disagree about the geometry. Cull and count; see the anomaly
        # accounting note at the top of this file for why this is not an error.
        _note_anomaly!(:segments_exhausted)
        return (final = nothing, pushes = Particle{T}[], ended = INJECTION_TRACE_MISMATCH)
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
    propagate_through_the_earth!(particle, prof, end_point, prem, bvh, rng) -> (finals, ended)

Propagate an injected neutrino from the Earth-entry point toward `end_point`
(END), returning its final states `finals`: a neutrino that reached its stop
without interacting, or a charged lepton that reached its box. A chain that ends
without one contributes no final state, and `ended` is the code of why
(`INJECTION_ABSORBED` or `INJECTION_TRACE_MISMATCH`; 0 if no chain ended so).

For the current leading chain this returns 0 or 1 final state; the caller
(`_inject_neutrino_event_impl`) owns the NeutrinoInjection contract of a single
`injection_final_state` and errors if more than one is returned. Reuses
TauRunner cross-section/interaction primitives for neutrino stepping and PROPOSAL
(via `_run_proposal_segments`) for charged-lepton transport, driven by an
explicit work stack: neutrino CC spawns a lepton, tau decay spawns a ν_τ
(regeneration). The stack supports future multi-product interactions (hadronic
showers, Glashow) that would return multiple final states.

`prof` is the column-depth profile of the track ([`_build_column_depth_profile`](@ref)).
A charged lepton made by an interaction starts at time zero and takes the time
PROPOSAL gives it; neutrino times carry no meaning.
Every draw is made with `rng`, and PROPOSAL's with its own RNG: seed both with
[`_seed_event_rng`](@ref) for a reproducible chain.
"""
function propagate_through_the_earth!(
    particle::Particle{T},
    prof::_ColumnDepthProfile,
    end_point,
    prem,
    bvh::BVHTree{T},
    rng::AbstractRNG,
) where {T<:Real}

    trxs = _tr_xs[]
    revd = reverse(particle.direction)

    stack = Particle{T}[particle]
    finals = Particle{T}[]
    ended = 0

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
            _charged_macrostep(p, prof, end_point, prem, bvh, rng)

        result.final !== nothing && push!(finals, result.final)
        result.ended == 0 || (ended = result.ended)
        append!(stack, result.pushes)
    end

    return (finals = finals, ended = ended)
end
