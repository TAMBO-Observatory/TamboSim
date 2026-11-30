"""
    proposal_propagate(particle::Particle, prem, bvh::BVHTree, seed=nothing) -> Tuple

Propagates a particle through the Earth using the PROPOSAL.jl library.

# Arguments
- `particle::Particle`: The initial particle state.
- `prem`: PREM sphere layers for ray tracing.
- `bvh`: BVH acceleration structure over the topography mesh.
- `seed`: An optional seed for the random number generator.

# Returns
- A tuple: `(losses, continuous_e, secondaries, final_state)`. If the
  particle's forward trajectory crosses no medium — it has already exited
  all PREM layers and the topography mesh — nothing is propagated:
  `losses`/`secondaries` are empty, `continuous_e` is zero, and
  `final_state` is a null `Particle` (NaN energy).
"""
function proposal_propagate(
    particle::Particle{T},
    prem,
    bvh::BVHTree{T},
    seed=nothing
) where {T<:Real}

    if !is_proposal_available()
        error("PROPOSAL not available. Call init_proposal(config) first.")
    end

    # Set random seed if provided
    seed = isnothing(seed) ? rand(Int32) : Int32(mod(seed, typemax(Int32)))
    PP.set_random_seed(seed)

    losses, continuous_e, secondaries, final_state, _ =
        _run_proposal_segments(particle, prem, bvh)
    return losses, continuous_e, secondaries, final_state
end

"""
    _near_rest(particle) -> Bool

Whether a charged lepton is too close to rest for PROPOSAL: its energy is below
`_NEAR_REST_FACTOR` × its rest energy. Just below the rest energy PROPOSAL throws
("Root must be bracketed in Bisection method!"); just above it, a decay comes back with
NaN energies (seen up to ~1.3 % above for τ and ~4 % for μ). TauRunner sets a CC lepton's
energy with a 1 GeV floor, not the lepton mass, so a CC with y ≈ 1 can make such a τ.
"""
_near_rest(p::Particle) =
    p.energy < _NEAR_REST_FACTOR * uconvert(u"GeV", first(particle_parameters[p.pdg]) * speedoflight^2)
const _NEAR_REST_FACTOR = 1.1

# A segment list and a caller-supplied `max_distance` are usually two independent
# traces of the same geometry, so the segments can fall a hair short of the cap.
# Anything under this counts as having reached it rather than as exhaustion.
const _SEGMENT_CAP_TOL = 1.0u"m"

"""
    _prem_segment_densities(particle, ixs, prem) -> Vector{density}

PREM density (g/cm³) for each segment of `ixs` along `particle`'s forward ray,
taken as the average density of the shell containing the segment's midpoint.
Uses the shell average rather than the pointwise PREM polynomial so the set of
distinct densities stays small — one per shell — which keeps the deep propagator
cache bounded. This matches how TauRunner assigns a density to each shell in
`generate_sphere_config`.
"""
function _prem_segment_densities(particle::Particle{T}, ixs, prem) where {T<:Real}
    earth = _tr_earth[]
    center = prem[1].center
    R_earth_m = TR.radius(earth) / TR.units.meter   # outer radius, meters (numeric)
    ρ = Vector{Quantity{T, mdim/ldim^3}}(undef, length(ixs))
    prv = 0.0u"m"
    for (idx, ix) in enumerate(ixs)
        mid = 0.5 * (prv + ix.distance)
        pos = mid * particle.direction + particle.position
        r_phys_m = ustrip(u"m", norm((pos - center).point))
        r_norm = clamp(r_phys_m / R_earth_m, 0.0, 1.0)
        ρ[idx] = (TR.get_average_density(earth, r_norm) / TR.units.DENSITY_CONV) * u"g/cm^3"
        prv = ix.distance
    end
    return ρ
end

"""
    _run_proposal_segments(particle, prem, bvh; max_distance=nothing, deep=false)
        -> (losses, continuous_e, secondaries, final_state, stop_reason)

Step `particle` forward through the rock/air segments its trajectory crosses,
propagating each with the cached PROPOSAL propagator for the local medium.

If `max_distance` (a length) is given, propagation stops once the cumulative
propagated distance reaches it — the trajectory's detector-side box edge.
`stop_reason` is one of:

- `:decayed`      — PROPOSAL reported a decay; `secondaries` holds the products.
- `:reached_cap`  — hit `max_distance` without decaying (only when bounded).
- `:exited`       — traversed every segment to the trajectory exit without
                    decaying or hitting the cap.
- `:no_medium`    — the trajectory crossed no medium at all (empty segment list);
                    `final_state` is a null `Particle`.
- `:at_rest`      — the lepton started at or near rest (`_near_rest`), so it was not
                    propagated: `final_state` is the particle as given, nothing else.

A τ whose energy or decay products come back from PROPOSAL non-finite is an error,
never passed on.
"""
function _run_proposal_segments(
    particle::Particle{T},
    prem,
    bvh::BVHTree{T};
    max_distance::Union{Nothing,Quantity}=nothing,
    deep::Bool=false,
) where {T<:Real}
    # A lepton at or near rest decays (τ) or stops (μ) where it is, and PROPOSAL can't
    # take one: see `_near_rest`. Nothing it makes can reach the detector, so stop it here.
    _near_rest(particle) && return Particle{T}[], 0.0u"GeV", Particle{T}[], particle, :at_rest

    cs = particle.position.coordinate_system
    ray = Ray(particle)
    ixs = intersect_all(prem, bvh, ray)

    densities = compute_density(ixs, particle.direction)
    lengths = compute_lengths(ixs)
    lepton_id = Int(particle.pdg)

    # `compute_density` reports only rock-or-air: every PREM shell crossing comes
    # back as ROCK_DENSITY. That is fine near the detector, where the rock really
    # is ~2.65 g/cm³, but the deep leg crosses shells from crust to inner core.
    # For those segments take the density from PREM itself.
    deep_densities = deep ? _prem_segment_densities(particle, ixs, prem) : nothing

    losses = Particle{T}[]
    secondaries = Particle{T}[]
    current_e = particle.energy
    continuous_e = 0.0u"GeV"
    accrued_d = 0.0u"m"
    accrued_t = particle.time

    # Null particle by default. If `ixs` is empty (particle already in air),
    # the loop below never runs and we signal a culled event via NaN energy.
    final_state = Particle(T)
    stop_reason = :no_medium   # no segments crossed (loop body never runs)

    for (idx, (l, density)) in enumerate(zip(lengths, densities))
        # Under a distance cap, the box edge may fall inside this segment.
        seg_len = l
        capped_here = false
        if max_distance !== nothing
            remaining = max_distance - accrued_d
            if remaining <= 0.0u"m"
                stop_reason = :reached_cap
                break
            end
            if remaining <= l
                seg_len = remaining
                capped_here = true
            end
        end

        is_rock = density > 1u"g/cm^3"
        medium = is_rock ? "StandardRock" : "Air"

        propagator = if deep
            # Air keeps its nominal density: PREM's outermost shell is rock all
            # the way to the top of the model, so it cannot describe atmosphere.
            # Rock takes the PREM shell density.
            rho = is_rock ? deep_densities[idx] : density
            deep_propagator(lepton_id, ustrip(u"g/cm^3", rho))
        else
            _propagator_cache[(lepton_id, medium)]
        end

        # Create PROPOSAL particle state
        # PROPOSAL uses MeV for energy and cm for distance
        particle_type = pdg_to_proposal_type(lepton_id)
        dir = particle.direction.point
        state = PP.ParticleState(
            particle_type,
            0.0, 0.0, 0.0,      # position (cm)
            dir[1], dir[2], dir[3],  # direction
            ustrip(current_e |> u"MeV");  # energy (MeV)
            time=0.0,
            propagated_distance=0.0
        )

        # Propagate through this segment
        max_dist_cm = ustrip(seg_len |> u"cm")
        propped_result = PP.propagate(propagator, state; max_distance=max_dist_cm, min_energy=0.0)

        # Get final state
        pp_final_state = PP.get_final_state(propped_result)
        current_e = PP.get_energy(pp_final_state) * u"MeV"
        # A τ's energy carries on into the regeneration chain or to CORSIKA: never let
        # a NaN through. (A μ that ranges out sometimes decays at rest with NaN products,
        # but nothing downstream uses a μ's decay.)
        abs(lepton_id) == 15 && !isfinite(ustrip(current_e)) &&
            error("_run_proposal_segments: PROPOSAL returned τ energy $current_e " *
                  "(started at $(particle.energy), segment $idx)")

        # Process stochastic losses
        n_stochastic = PP.get_stochastic_losses_count(propped_result)
        for i in 0:(n_stochastic - 1)
            loss = PP.get_stochastic_loss_at(propped_result, i)

            int_type = PP.get_type(loss)
            loss_e = PP.get_energy(loss) * u"MeV"
            prop_dist = PP.get_propagated_distance(loss) * u"cm"
            loss_time = PP.get_time(loss) * u"s"

            dist = accrued_d + prop_dist
            loss_t = accrued_t + T(ustrip(loss_time |> u"s")) * u"s"
            p = dist * particle.direction + particle.position

            pp_dir = PP.get_direction(loss)
            dir_vec = [PP.get_x(pp_dir), PP.get_y(pp_dir), PP.get_z(pp_dir)]
            dir = Direction(dir_vec, cs)

            l_particle = Particle(ParticleType(int_type), loss_e, p, dir, loss_t)
            push!(losses, l_particle)
        end

        # Get continuous energy loss directly from PROPOSAL
        continuous_e += PP.get_total_continuous_energy_loss(propped_result) * u"MeV"

        # Update final state
        final_dist = accrued_d + PP.get_propagated_distance(pp_final_state) * u"cm"
        final_t = accrued_t + T(PP.get_time(pp_final_state)) * u"s"
        p = final_dist * particle.direction + particle.position
        final_state = Particle(ParticleType(lepton_id), current_e, p, particle.direction, final_t)

        # Extract decay products if PROPOSAL reports a decay
        if PP.has_decay(propped_result)
            max_products = 10
            types_arr = zeros(Int32, max_products)
            energies_arr = zeros(Float64, max_products)
            dx_arr = zeros(Float64, max_products)
            dy_arr = zeros(Float64, max_products)
            dz_arr = zeros(Float64, max_products)

            n_products = PP.get_decay_products_to_array(
                propped_result, types_arr, energies_arr,
                dx_arr, dy_arr, dz_arr
            )

            abs(lepton_id) == 15 && !all(isfinite, @view energies_arr[1:n_products]) &&
                error("_run_proposal_segments: PROPOSAL returned τ decay products with " *
                      "energies $(energies_arr[1:n_products]) MeV (τ started at $(particle.energy))")
            for j in 1:n_products
                dp_dir = Direction([dx_arr[j], dy_arr[j], dz_arr[j]], cs)
                dp = Particle(
                    ParticleType(types_arr[j]),
                    energies_arr[j] * u"MeV",
                    final_state.position,
                    dp_dir,
                    final_state.time
                )
                push!(secondaries, dp)
            end
            stop_reason = :decayed
            break
        end

        accrued_d = final_dist
        accrued_t = final_t

        if capped_here
            stop_reason = :reached_cap
            break
        end

        stop_reason = :exited   # a full segment traversed; loop completion => exhaustion
    end

    # See `_SEGMENT_CAP_TOL`: don't report exhaustion when we effectively arrived.
    if max_distance !== nothing && stop_reason == :exited &&
       (max_distance - accrued_d) <= _SEGMENT_CAP_TOL
        stop_reason = :reached_cap
    end

    return losses, continuous_e, secondaries, final_state, stop_reason
end

"""
    proposal_propagation!(
        frames::TamboFrames,
        config::Dict;
        prefix::String="proposal",
        inkey::String="injection_final_state"
    )

Propagate the leptons produced by `inject!` through PREM + topography
using PROPOSAL. Mutates `frames` by snapshotting `config` onto the
existing M frame under `prefix`, then iterating over Q frames that
contain `inkey` and writing four new keys per event:

- `<prefix>_stochastic_losses`   — `Vector{Particle}` of discrete losses
  (bremsstrahlung, pair-production, hadronic, decay-tagged).
- `<prefix>_continuous_losses`   — total continuous (ionization) energy.
- `<prefix>_decay_products`      — `Vector{Particle}` of daughters from
  decay; empty if the lepton ranged out without decaying.
- `<prefix>_final_state`         — the lepton at the end of its tracked
  path (decay vertex or trajectory exit).

# Arguments
- `frames::TamboFrames`: must already have an M frame (run `inject!`
  first).
- `config::Dict`: parsed `[proposal]` TOML table. Consults
  `"seed"` (RNG seed) and any cross-section / parametrization
  settings that `init_proposal` knows about. Any other key is an error
  ([`check_proposal_config`](@ref)).

# Keyword arguments
- `prefix::String`: namespace for the config snapshot and per-Q-frame
  output keys. Default `"proposal"`.
- `inkey::String`: which Q-frame key carries the input lepton state.
  Default `"injection_final_state"`.

Q frames whose `inkey` particle has total energy at or below the
particle's rest energy (`particle_mass(pdg) * c²`) are skipped with a
warning: PROPOSAL requires kinetic energy > 0. The threshold is
per-PDG, so the same call can correctly handle electron, muon, and
tau injections.

Q frames whose lepton's forward trajectory crosses no medium — it has
already exited all PREM layers and the topography mesh (e.g. a very
high-energy near-horizontal event whose forced interaction vertex lands
off the mesh / above the atmosphere) — are likewise skipped, leaving no
`<prefix>_*` keys, so downstream stages drop them.
"""
function proposal_propagation!(
    frames::TamboFrames,
    config::Dict;
    prefix::String="proposal",
    inkey::String="injection_final_state"
)
    # Before the config is stamped on the M frame (init_proposal checks again).
    check_proposal_config(config)
    m_frame = _get_last_frame(frames, 'M')
    g_frame = m_frame.g_frame

    m_frame[prefix] = config
    init_proposal(config)

    prem = g_frame["prem"]
    bvh  = g_frame["bvh"]

    if !haskey(config, "seed")
        @warn "Deciding seed via RNG and adding to configuration"
        config["seed"] = rand(UInt32)
    end
    Random.seed!(config["seed"])

    q_frames = filter(f -> f.stream == 'Q', frames)

    @llama_showprogress "Propagating" for frame in q_frames
        haskey(frame, inkey) || continue
        final_state = frame[inkey]
        rest_energy = particle_mass(final_state.pdg) * speedoflight^2
        if final_state.energy <= rest_energy
            @warn "Skipping Q frame: $(final_state.pdg) energy $(final_state.energy) ≤ rest energy $(rest_energy)" maxlog=5
            continue
        end
        ls, contls, decay_products, propped_state = proposal_propagate(
            final_state, prem, bvh, rand(Int32)
        )
        # Lepton exited all media without propagating (vertex landed off-mesh /
        # above the atmosphere). Drop the event: leave no `proposal_*` keys so
        # downstream stages skip it via the missing-key convention.
        isnan(propped_state.energy) && continue
        frame["$(prefix)_stochastic_losses"] = ls
        frame["$(prefix)_continuous_losses"] = contls
        frame["$(prefix)_decay_products"] = decay_products
        frame["$(prefix)_final_state"] = propped_state
    end
end
