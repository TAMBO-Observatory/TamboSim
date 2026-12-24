include("testsetup.jl")
"""
Unit tests for the custom through-Earth propagation loop
(`src/injection/propagate_through_earth.jl`) and the bounded, density-aware
PROPOSAL segment stepper it drives (`_run_proposal_segments`).

Two things here are regression tests rather than plain unit tests:

- The deep-Earth charged-lepton leg must use PREM shell densities, not
  StandardRock's nominal 2.65 g/cm³. Propagating a tau through the mantle or core
  as though it were crustal rock under-counts the column depth by a factor of a
  few and badly overestimates deep-lepton survival.
- `_run_proposal_segments` must report `:reached_cap` when a distance cap is hit,
  including when the segment list falls a hair short of the cap through
  floating-point drift between two traces of the same geometry.
"""

import TamboSim: _ColumnDepthProfile, _e_of_Xcd, _Xcd_of_e, _neutrino_stop, particle_vacuum_range, particle_rock_range,
              _run_proposal_segments, _SEGMENT_CAP_TOL,
              generate_config, force_interaction_vertex,
              propagation_anomalies, reset_propagation_anomalies!,
              precompute_detector_properties, inject_neutrino_event,
              init_proposal, ParticleType, _cc_interaction, _total_cross_section,
              _lepton_energy_fraction, _vertex_column_depth,
              _build_column_depth_profile, _dist_from_end, _density_at,
              propagate_through_the_earth!, _neutrino_macrostep, _charged_macrostep,
              _lepton_box_length, _muon_box, segment_media, Medium, AIR, STANDARD_ROCK,
              _propagator, PROPOSAL_DENSITY_DIGITS,
              sample_detector_point, validate_earth_trajectory,
              ROCK_DENSITY, AIR_DENSITY, proposal_propagate

const PP = TamboSim.PP
const TR = TamboSim.TR
const JSON3 = TamboSim.JSON3

"Synthetic three-segment profile: 2 km at 2.6, 3 km at 5.0, 4 km at 11.0 g/cm³."
function _synthetic_profile()
    e_bkpt = [0.0u"m", 2000.0u"m", 5000.0u"m", 9000.0u"m"]
    ρ = [0.0u"g/cm^3", 2.6u"g/cm^3", 5.0u"g/cm^3", 11.0u"g/cm^3"]
    Xcd = [0.0u"g/cm^2"]
    for k in 2:4
        push!(Xcd, Xcd[k-1] + uconvert(u"g/cm^2", ρ[k] * (e_bkpt[k] - e_bkpt[k-1])))
    end
    return _ColumnDepthProfile(e_bkpt, Xcd, ρ, e_bkpt[end], Xcd[end])
end

"""
    _trace_trajectory(chord_lo, chord_hi, prem, bvh, cs, detector_region, detector_props, as)
        -> (d, ixs)

The first seeded trajectory whose Earth-entry-to-END chord lies in
`[chord_lo, chord_hi]`, traced exactly as `_inject_neutrino_event_impl` traces it
(sampled direction, visible detector point, masked backward ray). `d` is the
neutrino direction and `ixs` the intersection list the loop is handed.
"""
function _trace_trajectory(chord_lo, chord_hi, prem, bvh, cs, detector_region, detector_props, as)
    Random.seed!(20260822)
    for _ in 1:20_000
        d = rand(as, cs)
        p, _ = sample_detector_point(detector_props.triangles, detector_props.normals,
                                     detector_props.areas, detector_props.bvh, d, cs, 1e-6u"m")
        isnothing(p) && continue
        ixs, _ = validate_earth_trajectory(prem, bvh, detector_region, p, reverse(d))
        isnothing(ixs) && continue
        chord_lo <= last(ixs).distance - first(ixs).distance <= chord_hi && return d, ixs
    end
    error("no trajectory with a chord in [$chord_lo, $chord_hi]")
end

"""
    _replay_chain(particle, ixs, end_point, prem, bvh, seed) -> (finals, steps, prof)

Run `propagate_through_the_earth!`'s work stack by hand, seeded the same way,
recording every macro-step as `(input, result)`. The finals must match the
driver's; the steps let a test check each macro-step's contract on a real chain.
"""
function _replay_chain(particle, ixs, end_point, prem, bvh, seed)
    rng = TamboSim._seed_event_rng(seed)
    revd = reverse(particle.direction)
    prof = _build_column_depth_profile(ixs, prem, revd)
    stack = [particle]
    finals = typeof(particle)[]
    steps = []
    while !isempty(stack)
        p = pop!(stack)
        r = TamboSim._is_neutrino(p.pdg) ?
            _neutrino_macrostep(p, prof, end_point, revd, TamboSim._tr_xs[], rng) :
            _charged_macrostep(p, prof, end_point, prem, bvh, rng)
        push!(steps, (p, r))
        r.final !== nothing && push!(finals, r.final)
        append!(stack, r.pushes)
    end
    return finals, steps, prof
end

"What one macro-step did, from its input `p` and result `r`."
function _step_kind(p, r)
    if TamboSim._is_neutrino(p.pdg)
        r.final !== nothing && return r.final === p ? :nu_in_box : :nu_to_edge
        isempty(r.pushes) && return :nu_killed
        return r.pushes[1].pdg == p.pdg ? :nc : :cc
    end
    r.final !== nothing && return r.final === p ? :lepton_in_box : :lepton_to_edge
    return isempty(r.pushes) ? :lepton_killed : :regenerated
end

"Distance from END of where `p` stops: a neutrino's stop, or a charged lepton's box edge."
function _box_length(p, prof)
    if TamboSim._is_neutrino(p.pdg)
        tr_p = TR.Particle(TR.ParticleType(Int(p.pdg)), ustrip(u"eV", p.energy), 0.0, TamboSim._tr_xs[])
        return _e_of_Xcd(prof, _neutrino_stop(p, tr_p, prof))   # τ box for ν_τ, μ box for ν_μ
    end
    return _lepton_box_length(p, prof)
end

"""
    _chain_violations(steps, prof, end_point, revd) -> Vector{String}

Every way the replayed `steps` break a macro-step's contract; empty when none do.
Neutrino stops are exact (the loop places the neutrino there); charged-lepton box
edges come out of PROPOSAL's capped transport, so they get `_SEGMENT_CAP_TOL`.
"""
function _chain_violations(steps, prof, end_point, revd)
    tol = 1e-3u"m"
    bad = String[]
    dist(q) = _dist_from_end(end_point, q.position)
    for (p, r) in steps
        kind = _step_kind(p, r)
        box = _box_length(p, prof)
        note(msg) = push!(bad, "$kind ($(p.pdg) at $(dist(p)), $(p.energy)): $msg")
        out = r.final === nothing ? r.pushes : [r.final; r.pushes]
        length(r.pushes) <= 1 || note("more than one follow-on particle")
        for q in out
            # On the injection ray, between END and the step's start, no energy gained.
            # (PROPOSAL places a lepton along its starting direction, so the chain
            # stays on the ray up to rounding.)
            norm((q.position - (dist(q) * revd + end_point)).point) <= tol || note("left the ray")
            dist(q) <= dist(p) + tol || note("moved away from END")
            q.energy <= p.energy || note("gained energy")
        end
        if kind in (:nu_in_box, :lepton_in_box)
            dist(p) <= box + tol || note("exited as it stands before reaching its stop or box")
        elseif kind == :nu_to_edge
            (r.final.pdg == p.pdg && r.final.energy == p.energy) || note("final is not the input neutrino")
            isapprox(dist(r.final), box; atol=tol) || note("final not at its stop $box")
        elseif kind == :lepton_to_edge
            r.final.pdg == p.pdg || note("final changed flavor")
            isapprox(dist(r.final), box; atol=_SEGMENT_CAP_TOL) || note("final not at the box edge $box")
        elseif kind == :cc
            abs(Int(r.pushes[1].pdg)) == abs(Int(p.pdg)) - 1 || note("CC pushed $(r.pushes[1].pdg)")
            dist(r.pushes[1]) > box || note("interacted past its stop")
        elseif kind == :nc
            dist(r.pushes[1]) > box || note("interacted past its stop")
        elseif kind == :regenerated
            (abs(Int(p.pdg)) == 15 && abs(Int(r.pushes[1].pdg)) == 16) || note("not a τ → ν_τ regeneration")
            dist(r.pushes[1]) >= box - _SEGMENT_CAP_TOL || note("decayed inside its box")
        elseif kind == :nu_killed
            abs(Int(p.pdg)) == 12 || note("only a ν_e CC may end a neutrino chain")
        elseif kind == :lepton_killed
            abs(Int(p.pdg)) == 13 || note("only a muon may end a charged-lepton chain")
        end
        # A step that ends its chain says it was absorbed; any other step says nothing.
        r.ended == (kind in (:nu_killed, :lepton_killed) ? TamboSim.INJECTION_ABSORBED : 0) ||
            note("$kind step ended with code $(r.ended)")
    end
    return bad
end

_same_particle(a, b) =
    a.pdg == b.pdg && a.energy == b.energy && a.position.point == b.position.point

"""
    _run_chains(nu, ixs, prem, bvh, seeds) -> (kinds, violations, finals)

Drive `nu` through `propagate_through_the_earth!` once per seed, and check each
run against its replay (same finals, same seed gives the same answer) and each
replayed step against its contract. Returns the set of step kinds seen, all
contract violations, and the driver's finals for each seed.
"""
function _run_chains(nu, ixs, prem, bvh, seeds)
    end_point = first(ixs).point
    revd = reverse(nu.direction)
    kinds = Set{Symbol}()
    violations = String[]
    all_finals = Vector{typeof(nu)}[]
    prof = _build_column_depth_profile(ixs, prem, revd)
    for seed in seeds
        finals = propagate_through_the_earth!(nu, prof, end_point, prem, bvh, TamboSim._seed_event_rng(seed)).finals
        again = propagate_through_the_earth!(nu, prof, end_point, prem, bvh, TamboSim._seed_event_rng(seed)).finals
        replayed, steps, _ = _replay_chain(nu, ixs, end_point, prem, bvh, seed)
        push!(all_finals, finals)
        (length(again) == length(finals) && all(_same_particle.(again, finals))) ||
            push!(violations, "seed $seed: not deterministic")
        (length(replayed) == length(finals) && all(_same_particle.(replayed, finals))) ||
            push!(violations, "seed $seed: driver and replay disagree")
        for (p, r) in steps
            push!(kinds, _step_kind(p, r))
        end
        append!(violations, "seed $seed: " .* _chain_violations(steps, prof, end_point, revd))
    end
    return kinds, violations, all_finals
end

function run_propagate_through_earth_tests()

    @testset "Column-depth profile" begin
        prof = _synthetic_profile()

        # Breakpoints must land exactly on the tabulated column depths.
        for k in 1:length(prof.e_bkpt)
            @test _Xcd_of_e(prof, prof.e_bkpt[k]) ≈ prof.Xcd[k] rtol=1e-12
        end

        # Within a segment the profile is linear in the segment density.
        @test _Xcd_of_e(prof, 1000.0u"m") ≈ uconvert(u"g/cm^2", 2.6u"g/cm^3" * 1000.0u"m") rtol=1e-12
        @test _Xcd_of_e(prof, 3500.0u"m") ≈
              prof.Xcd[2] + uconvert(u"g/cm^2", 5.0u"g/cm^3" * 1500.0u"m") rtol=1e-12

        # Round-trip both ways across every segment, including across breakpoints.
        for e in (0.0u"m", 500.0u"m", 2000.0u"m", 3500.0u"m", 5000.0u"m", 7000.0u"m", 9000.0u"m")
            @test _e_of_Xcd(prof, _Xcd_of_e(prof, e)) ≈ e rtol=1e-9 atol=1e-6u"m"
        end
        for f in (0.0, 0.1, 0.25, 0.5, 0.75, 0.9, 1.0)
            X = f * prof.Xcd_total
            @test _Xcd_of_e(prof, _e_of_Xcd(prof, X)) ≈ X rtol=1e-9 atol=1e-6u"g/cm^2"
        end

        # Both maps clamp instead of extrapolating.
        @test _Xcd_of_e(prof, -1.0u"m") == 0.0u"g/cm^2"
        @test _Xcd_of_e(prof, 2 * prof.L_track) == prof.Xcd_total
        @test _e_of_Xcd(prof, -1.0u"g/cm^2") == 0.0u"m"
        @test _e_of_Xcd(prof, 2 * prof.Xcd_total) == prof.L_track

        # A single-density profile must reduce to the analytic chord X = ρ·L.
        ρ0 = 3.3u"g/cm^3"
        L = 12_000.0u"m"
        X0 = uconvert(u"g/cm^2", ρ0 * L)
        uniform = _ColumnDepthProfile([0.0u"m", L], [0.0u"g/cm^2", X0],
                                      [0.0u"g/cm^3", ρ0], L, X0)
        for f in (0.05, 0.3, 0.8)
            @test _Xcd_of_e(uniform, f * L) ≈ f * X0 rtol=1e-12
            @test _e_of_Xcd(uniform, f * X0) ≈ f * L rtol=1e-12
        end
    end

    @testset "Forced vertex: uniform, or attenuated across the forced region" begin
        rng = Random.MersenneTwister(7)
        X = 1e6u"g/cm^2"
        x = ustrip(u"g/cm^2", X)
        # infinite attenuation depth: uniform in [0, X]
        u = [ustrip(u"g/cm^2", _vertex_column_depth(X, Inf * u"g/cm^2", rng)) for _ in 1:20_000]
        @test all(0 .<= u .<= x)
        @test sum(u) / length(u) ≈ x / 2 rtol=0.02
        # finite: the depth s = X − (column depth from END) into the forced region,
        # counted from its far end where the neutrino enters, follows exp(−s/λ)
        # truncated to [0, X]
        for λ in (2e6u"g/cm^2", 5e5u"g/cm^2")
            l = ustrip(u"g/cm^2", λ)
            s = [x - ustrip(u"g/cm^2", _vertex_column_depth(X, λ, rng)) for _ in 1:20_000]
            @test all(0 .<= s .<= x)
            @test sum(s) / length(s) ≈ l - x * exp(-x / l) / (-expm1(-x / l)) rtol=0.02
        end
    end

    @testset "One media model: terrain air, standard rock, PREM below" begin
        earth = TamboSim._tr_earth[]
        R = TamboSim.TR.radius(earth) / TamboSim.TR.units.meter * u"m"
        cs = CoordinateSystem(SVector{3}([0.0u"m", 0.0u"m", 0.0u"m"]),
                              SMatrix{3, 3, Float64, 9}([1.0 0.0 0.0; 0.0 1.0 0.0; 0.0 0.0 1.0]))
        prem = [Sphere(Coordinate(0.0u"m", 0.0u"m", 0.0u"m", cs), R)]
        revd = Direction([1.0, 0.0, 0.0], cs)

        # Ridge, valley, ridge along a ray at the top of the Earth model. Stretch k
        # ends at intersections[k]: a terrain normal along the ray is rock, one
        # against it air. Rock up here is the standard rock on top of PREM.
        ix(x, nx) = TriangleIntersection(Coordinate(x, 0.0u"m", R, cs), Direction([nx, 0.0, 0.0], cs),
                                         x, 0.0, 0.0, true, 1)
        ixs = Intersection{Float64}[ix(0.0u"m", 1.0), ix(2000.0u"m", 1.0),
                                    ix(5000.0u"m", -1.0), ix(9000.0u"m", 1.0)]
        @test segment_media(ixs[1].point, ixs, revd, prem) ==
              [STANDARD_ROCK, STANDARD_ROCK, AIR, STANDARD_ROCK]

        # The neutrino's profile reads the same media, with no medium before END.
        prof = _build_column_depth_profile(ixs, prem, revd)
        @test prof.ρ == [0.0u"g/cm^3", ROCK_DENSITY, AIR_DENSITY, ROCK_DENSITY]
        # The 3 km valley adds only 3 km of air to the column depth.
        @test prof.Xcd[3] - prof.Xcd[2] ≈ uconvert(u"g/cm^2", AIR_DENSITY * 3000.0u"m") rtol=1e-12
        # The density at a distance from END is that of the stretch it lies in.
        @test _density_at(prof, 1000.0u"m") == ROCK_DENSITY
        @test _density_at(prof, 4000.0u"m") == AIR_DENSITY
        @test _density_at(prof, 0.0u"m") == ROCK_DENSITY        # END itself: the first stretch
        @test _density_at(prof, 2 * prof.L_track) == ROCK_DENSITY

        # Rock below the top 3 km is TauRunner's Earth density averaged along the
        # stretch. A 2000 km chord through the lower mantle, from 5099 km down to
        # 5000 km and back up: the average matches fine sampling of the same density.
        sx(x, z) = SphereIntersection(Coordinate(x, 0.0u"m", z, cs), Direction([0.0, 0.0, 1.0], cs),
                                      x, true)
        a = Coordinate(-1.0e6u"m", 0.0u"m", 5.0e6u"m", cs)
        m = only(segment_media(a, Intersection{Float64}[sx(1.0e6u"m", 5.0e6u"m")], revd, prem))
        @test m.name == "StandardRock"
        ρ_TR(r) = TamboSim.TR.get_density(earth, ustrip(NoUnits, r / R)) / TamboSim.TR.units.DENSITY_CONV
        xs = range(-1000.0, 1000.0, length = 200_001)
        fine = sum(x -> ρ_TR(hypot(x, 5000.0) * u"km"), xs) / length(xs) * u"g/cm^3"
        @test m.density ≈ fine rtol=1e-6
        @test 4.4u"g/cm^3" < m.density < 5.6u"g/cm^3"
        # The midpoint alone (r = 5000 km) is denser than the average.
        @test ρ_TR(5000.0u"km") * u"g/cm^3" > m.density

        # A geometry whose outer sphere is not TauRunner's Earth is refused.
        small = [Sphere(Coordinate(0.0u"m", 0.0u"m", 0.0u"m", cs), R - 2.0u"km")]
        @test_throws ErrorException segment_media(ixs[1].point, ixs, revd, small)
    end

    @testset "TauRunner's Earth is PREM to 6368 km under 3 km of rock" begin
        TR = TamboSim.TR
        earth = TamboSim._tr_earth[]
        @test TR.radius(earth) / TR.units.km ≈ 6371.0
        ρ(r_km) = TR.get_density(earth, r_km / 6371.0) / TR.units.DENSITY_CONV * u"g/cm^3"
        @test ρ(6370.0) == ROCK_DENSITY
        @test ρ(6360.0) ≈ 2.6u"g/cm^3"
        # PREM's polynomials are in r / 6371 km: lower mantle at 5000 km
        x = 5000.0 / 6371.0
        @test ρ(5000.0) ≈ (7.9565 - 6.4761x + 5.5283x^2 - 3.0807x^3) * u"g/cm^3" rtol=1e-12
    end

    @testset "Anomaly counters" begin
        reset_propagation_anomalies!()
        @test isempty(propagation_anomalies())
        TamboSim._note_anomaly!(:segments_exhausted)
        TamboSim._note_anomaly!(:segments_exhausted)
        TamboSim._note_anomaly!(:lepton_at_rest)
        counts = propagation_anomalies()
        @test counts[:segments_exhausted] == 2
        @test counts[:lepton_at_rest] == 1
        # The accessor must hand back a copy, not the live table.
        counts[:segments_exhausted] = 99
        @test propagation_anomalies()[:segments_exhausted] == 2
        reset_propagation_anomalies!()
        @test isempty(propagation_anomalies())
    end

    @testset "PROPOSAL config generation" begin
        # Configs differing in anything (cuts, density, cross sections) must not
        # collide on one path; a shared path means whichever was written last wins.
        nominal = generate_config(15, "StandardRock", 0.5, 0.05, true)
        deep    = generate_config(15, "StandardRock", -1, 1e-3, true)
        dense   = generate_config(15, "StandardRock", -1, 1e-3, true; mass_density=11.0)
        brems(p) = Dict("brems" => Dict("parametrization" => p, "lpm" => true))
        kkp     = generate_config(15, "StandardRock", 0.5, 0.05, true; cross_sections=brems("KelnerKokoulinPetrukhin"))
        abb     = generate_config(15, "StandardRock", 0.5, 0.05, true; cross_sections=brems("AndreevBezrukovBugaev"))
        @test length(unique([nominal, deep, dense, kkp, abb])) == 5
        # The same config is the same file.
        @test generate_config(15, "StandardRock", 0.5, 0.05, true) == nominal

        parsed = JSON3.read(read(dense, String))
        @test parsed["sectors"][1]["density_distribution"]["mass_density"] == 11.0
        @test !haskey(JSON3.read(read(deep, String))["sectors"][1], :density_distribution)
    end

    # ---- Everything below needs PROPOSAL and the real geometry ----

    tables_path = get_tambosim_path() * "/resources/proposal_tables"
    init_proposal(Dict("tablespath" => tables_path, "vcut" => 0.5))
    if !TamboSim.is_proposal_available()
        @warn "PROPOSAL unavailable; skipping deep-leg propagation tests"
        return
    end

    rock(ρ) = Medium("StandardRock", ρ * u"g/cm^3")
    deep_propagator(id, ρ) = _propagator(id, rock(ρ); deep = true)

    @testset "Propagators by medium, cuts and density" begin
        lazy = TamboSim._lazy_propagator_cache
        # Nominal media with the config's cuts come from the propagators init_proposal built.
        @test _propagator(13, STANDARD_ROCK) === TamboSim._propagator_cache[(13, "StandardRock")]
        @test _propagator(15, AIR) === TamboSim._propagator_cache[(15, "Air")]
        # Everything else is built once, on first use, and kept.
        @test deep_propagator(13, 2.65) === deep_propagator(13, 2.65)
        @test deep_propagator(13, 2.65) !== deep_propagator(13, 11.0)
        @test _propagator(13, STANDARD_ROCK; deep = true) !== _propagator(13, STANDARD_ROCK)
        @test _propagator(13, AIR; deep = true) === _propagator(13, AIR; deep = true)
        # Rock in PREM, with either cuts, is rounded to 0.01 g/cm³: densities that round
        # alike share a propagator, and the key holds the rounded density.
        @test PROPOSAL_DENSITY_DIGITS == 2
        @test _propagator(13, rock(4.4012)) === _propagator(13, rock(4.3996))
        @test _propagator(13, rock(4.4012)) !== _propagator(13, rock(4.4112))
        @test haskey(lazy, (false, 13, "StandardRock", 4.4))
        @test deep_propagator(13, 4.4012) === lazy[(true, 13, "StandardRock", 4.4)]
        # init_proposal starts the lazy cache afresh.
        init_proposal(Dict("tablespath" => tables_path, "vcut" => 0.5))
        @test isempty(lazy)

        # The override must actually reach PROPOSAL. Same particle, same seed,
        # same *geometric* distance: denser rock is more column depth, so it must
        # take more energy. This is the regression guard for propagating the deep
        # leg through mantle and core at StandardRock's nominal 2.65 g/cm³.
        function survive(rho, E_MeV, dist_cm)
            PP.set_random_seed(Int32(20260820))
            st = PP.ParticleState(PP.PARTICLE_TYPE_MUMINUS, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0,
                                  E_MeV; time=0.0, propagated_distance=0.0)
            res = PP.propagate(deep_propagator(13, rho), st;
                               max_distance=dist_cm, min_energy=0.0)
            return PP.get_energy(PP.get_final_state(res))
        end

        e_crust  = survive(2.6,  1e12, 3e5)   # 1e6 GeV muon, 3 km
        e_mantle = survive(5.0,  1e12, 3e5)
        e_core   = survive(11.0, 1e12, 3e5)
        @test e_crust > e_mantle > e_core

        # Not just ordered — the effect is large. Treating core rock as crust
        # would be a multi-fold error in the surviving energy, which is the whole
        # point of the override.
        @test e_crust > 1.5 * e_core
    end

    geometry_path = get_tambosim_path() * "/resources/geometry/colca_valley_3000.jld2"
    frames_geo = load_frames(geometry_path)
    g_frame = TamboSim._get_last_frame(frames_geo, 'G')
    prem = g_frame["prem"]
    bvh  = g_frame["bvh"]

    # A real through-Earth trajectory: take the Earth-entry state of a seeded
    # injection, whose direction points into the Earth by construction.
    d_frame = TamboSim._get_last_frame(frames_geo, 'D')
    cs = g_frame["cs"]
    detector_props = precompute_detector_properties(g_frame["topography"],
                                                    d_frame["detector_region"])
    as = UniformAngularSampler(deg2rad(0.0), deg2rad(117.0), deg2rad(90.0), deg2rad(290.0))
    pl = UnitfulPowerLawSampler(1.0, 3e5u"GeV", 1e9u"GeV")

    Random.seed!(4242)
    entry = nothing
    for _ in 1:50
        istate, _, _, _ = inject_neutrino_event(16, prem, bvh, cs, d_frame["detector_region"],
                                                as, pl, detector_props; tr_seed=rand(UInt32))
        if !isnan(ustrip(u"GeV", istate.energy))
            entry = istate
            break
        end
    end
    @test entry !== nothing
    entry === nothing && return

    @testset "A tau neutrino stops at the tau box, capped at λ/100" begin
        prof = _synthetic_profile()
        trp(pdg, E) = TR.Particle(TR.ParticleType(pdg), ustrip(u"eV", E), 0.0, TamboSim._tr_xs[])
        λ(pdg, E) = TamboSim._interaction_column_depth(trp(pdg, E))
        @test TamboSim.NU_TAU_STOP_MAX_LAMBDA_FRACTION == 1e-2
        # Up to ~40 PeV the tau box is the shorter one and sets the stop.
        for E in (1e5u"GeV", 1e6u"GeV", 1e7u"GeV"), pdg in (16, -16)
            nu = Particle(ParticleType(pdg), E, entry.position, entry.direction)
            box = _Xcd_of_e(prof, particle_vacuum_range(ParticleType(sign(pdg) * 15), E, 1e-3))
            @test box < λ(pdg, E) / 100
            @test _neutrino_stop(nu, trp(pdg, E), prof) ≈ box rtol=1e-12
        end
        # At 1 EeV the tau box (338 km) is most of λ (≈ 410 km of rock): the cap sets it.
        for pdg in (16, -16)
            E = 1e9u"GeV"
            nu = Particle(ParticleType(pdg), E, entry.position, entry.direction)
            @test λ(pdg, E) / 100 < prof.Xcd_total
            @test _neutrino_stop(nu, trp(pdg, E), prof) ≈ λ(pdg, E) / 100 rtol=1e-12
        end
        # Both longer than the track: the stop lies at or beyond the Earth entry, so
        # the whole track is the forced region.
        short = _ColumnDepthProfile([0.0u"m", 1000.0u"m"], [0.0u"g/cm^2", 2.65e5u"g/cm^2"],
                                    [0.0u"g/cm^3", 2.65u"g/cm^3"], 1000.0u"m", 2.65e5u"g/cm^2")
        nu = Particle(ParticleType(16), 1e8u"GeV", entry.position, entry.direction)
        @test λ(16, 1e8u"GeV") / 100 > short.Xcd_total
        @test _neutrino_stop(nu, trp(16, 1e8u"GeV"), short) >= short.Xcd_total
        @test _e_of_Xcd(short, _neutrino_stop(nu, trp(16, 1e8u"GeV"), short)) == short.L_track
    end

    @testset "A muon neutrino stops at the muon box, not at λ/1000" begin
        prof = _synthetic_profile()
        for E in (1e5u"GeV", 1e6u"GeV", 1e7u"GeV"), pdg in (14, -14)
            nu = Particle(ParticleType(pdg), E, entry.position, entry.direction)
            box = uconvert(u"g/cm^2", particle_rock_range(ParticleType(sign(pdg) * 13), E))
            @test _neutrino_stop(nu, nothing, prof) ≈ box rtol=1e-12
        end
        # A ν_e stops at a fixed fraction of its interaction length.
        for E in (1e5u"GeV", 1e8u"GeV")
            nue = Particle(ParticleType(12), E, entry.position, entry.direction)
            tr_e = TR.Particle(TR.ParticleType(12), ustrip(u"eV", E), 0.0, TamboSim._tr_xs[])
            @test _neutrino_stop(nue, tr_e, prof) ≈
                  TamboSim.NU_E_STOP_LAMBDA_FRACTION * TamboSim._interaction_column_depth(tr_e) rtol=1e-12
        end
        # A muon box longer than the track puts the stop at or beyond the Earth entry:
        # the whole track is the forced region.
        nu = Particle(ParticleType(14), 1e9u"GeV", entry.position, entry.direction)
        @test _neutrino_stop(nu, nothing, prof) > prof.Xcd_total
        @test _e_of_Xcd(prof, _neutrino_stop(nu, nothing, prof)) == prof.L_track
    end

    @testset "The forced interaction uses the propagation's cross sections" begin
        TR = TamboSim.TR
        trxs = TamboSim._tr_xs[]
        zs = TR.Particles.NEUTRINO_DIFF_ENERGY_FRACTIONS
        rng = Random.MersenneTwister(17)
        for E in (1e6u"GeV", 1e8u"GeV"), pdg in (16, -16)
            nu = Particle(ParticleType(pdg), E, entry.position, entry.direction)
            Ein = ustrip(u"eV", E)
            tr_nu = TR.Particle(TR.ParticleType(pdg), Ein, 0.0, trxs)
            # the CC and total interaction depths the through-Earth step samples its steps from
            λcc = TR.get_interaction_depth(tr_nu, :CC)
            λtot = TR.get_total_interaction_depth(tr_nu)
            @test _total_cross_section(nu) ≈ TR.Particles.ISOSCALAR_MASS / λtot / TR.units.cm^2 * u"cm^2" rtol=1e-10

            sigma, eout, dsigma = _cc_interaction(nu, rng)
            @test sigma ≈ TR.Particles.ISOSCALAR_MASS / λcc / TR.units.cm^2 * u"cm^2" rtol=1e-10
            @test 0.0u"GeV" < eout < E
            # dsigma is dσ/dz at the drawn z. Summed over TauRunner's z grid, dσ/dz gives
            # back σ_CC to the table's accuracy (1–2% at these energies).
            z = _lepton_energy_fraction(Ein, ustrip(u"eV", eout))
            @test any(zi -> isapprox(zi, z; atol=1e-9), zs)
            dσdz(zi) = TamboSim._tr_area(Ein * TR.differential_cross_section(trxs, Ein, zi, TamboSim._nutype(pdg), :CC))
            @test dsigma ≈ dσdz(z) rtol=1e-12
            @test sum(dσdz, zs) * step(range(0, 1, length=1000)) ≈ sigma rtol=0.05

            # eout is drawn from dσ/dz: the mean of many draws is its mean z.
            w = dσdz.(zs)
            zmean = sum(zs .* w) / sum(w)
            zsd = sqrt(sum((zs .- zmean) .^ 2 .* w) / sum(w))
            draws = [_lepton_energy_fraction(Ein, ustrip(u"eV", _cc_interaction(nu, rng)[2])) for _ in 1:2000]
            @test abs(sum(draws) / length(draws) - zmean) < 5 * zsd / sqrt(length(draws))
        end
    end

    @testset "Forcing is limited to TauRunner's differential table" begin
        trxs = TamboSim._tr_xs[]
        E_min, E_max = TamboSim._forced_energy_range()
        @test E_min ≈ 1e3u"GeV" rtol=1e-9
        @test E_max ≈ 1e12u"GeV" rtol=1e-9
        # Outside the table TauRunner returns its edge value: the lepton-energy
        # spectrum below E_min would be the one at E_min.
        # (differential_cross_section divides the tabulated value by E; undo that.)
        tabulated(E_GeV) = TamboSim.TR.differential_cross_section(trxs, E_GeV * 1e9, 0.5, "nu", :CC) * E_GeV
        # Equal up to rounding: the last bit differs between platforms.
        @test tabulated(100.0) ≈ tabulated(ustrip(u"GeV", E_min)) rtol=1e-12
        @test tabulated(500.0) ≈ tabulated(ustrip(u"GeV", E_min)) rtol=1e-12
        @test !isapprox(tabulated(2e3), tabulated(ustrip(u"GeV", E_min)); rtol=1e-3)
    end

    @testset "The lepton energy fraction is read back from interact!" begin
        # interact! sets E_out = z (E_in − EMIN) + EMIN, for z on its grid; reading z
        # back from E_out lands on that grid.
        TR = TamboSim.TR
        for Ein in (1e14, 1e17), seed in 1:20
            tr_nu = TR.Particle(TR.ParticleType(16), Ein, 0.0, TamboSim._tr_xs[])
            TR.interact!(tr_nu, :CC; rng = Random.MersenneTwister(seed))
            z = _lepton_energy_fraction(Ein, tr_nu.energy)
            @test any(zi -> isapprox(zi, z; atol=1e-9), TR.Particles.NEUTRINO_DIFF_ENERGY_FRACTIONS)
        end
    end

    @testset "A through-Earth ray sees PREM densities, not nominal rock" begin
        muon = Particle(ParticleType(13), 1e6u"GeV", entry.position, entry.direction)
        ixs = intersect_all(prem, bvh, Ray(muon))
        @test !isempty(ixs)

        media = segment_media(muon.position, ixs, muon.direction, prem)
        @test length(media) == length(ixs)
        is_rock = [m.name == "StandardRock" for m in media]
        @test count(is_rock) > 1
        @test any(.!is_rock)      # this ray crosses an air gap near the detector too
        @test all(m -> m == AIR, media[.!is_rock])
        # Every rock value is a physical density of TauRunner's Earth.
        ρ = [m.density for m in media[is_rock]]
        @test all(2.5u"g/cm^3" .<= ρ .<= 13.1u"g/cm^3")
        # The trajectory enters the Earth, so some rock is denser than the crust.
        @test maximum(ρ) > 2.7u"g/cm^3"
    end

    @testset "Bounded segment stepping reports :reached_cap" begin
        muon = Particle(ParticleType(13), 1e7u"GeV", entry.position, entry.direction)
        cap = 1.0u"km"
        _, _, _, final_state, stop_reason =
            _run_proposal_segments(muon, prem, bvh; max_distance=cap, deep=true)

        @test stop_reason == :reached_cap
        @test !isnan(ustrip(u"GeV", final_state.energy))
        travelled = norm((final_state.position - muon.position).point)
        @test travelled ≈ cap rtol=1e-6
        # A cap is a cap: PROPOSAL must not overshoot it.
        @test travelled <= cap + _SEGMENT_CAP_TOL
        # Bounded propagation still costs energy.
        @test final_state.energy < muon.energy

        # An unbounded run over the same ray goes strictly further.
        _, _, _, unbounded, unbounded_reason =
            _run_proposal_segments(muon, prem, bvh; deep=true)
        @test unbounded_reason in (:exited, :decayed)
        @test norm((unbounded.position - muon.position).point) > cap
    end

    # ---- The loop itself, on trajectories traced as injection traces them ----

    trace(lo, hi) = _trace_trajectory(lo, hi, prem, bvh, cs, d_frame["detector_region"],
                                      detector_props, as)
    d_deep,  ixs_deep  = trace(5000.0u"km", 9000.0u"km")   # down into the mantle
    d_mid,   ixs_mid   = trace(150.0u"km", 400.0u"km")     # crust only
    d_short, ixs_short = trace(30.0u"km", 100.0u"km")      # a few muon boxes at most

    @testset "Column-depth profile along a traced ray" begin
        # The committed geometry's outer sphere is TauRunner's surface.
        @test maximum(s.radius for s in prem) ≈ 6371.0u"km" atol=1.0u"m"
        ixs = ixs_deep
        END = first(ixs).point

        prof = _build_column_depth_profile(ixs, prem, reverse(d_deep))
        # The profile's densities are the ray's media from END on.
        media = segment_media(END, ixs, reverse(d_deep), prem)
        @test prof.ρ[1] == 0.0u"g/cm^3"     # nothing before END
        @test prof.ρ[2:end] == [m.density for m in media[2:end]]
        @test all(0.0u"g/cm^3" .<= prof.ρ .<= 13.1u"g/cm^3")
        @test maximum(prof.ρ) > 3.3u"g/cm^3"   # the chord reaches the mantle
        @test prof.e_bkpt[1] == 0.0u"m"
        @test prof.Xcd[1] == 0.0u"g/cm^2"
        @test issorted(prof.e_bkpt)
        @test issorted(prof.Xcd)
        @test prof.L_track == prof.e_bkpt[end]
        @test prof.Xcd_total == prof.Xcd[end]

        # Breakpoints are geometric distances from END, the same measure the loop
        # applies to particle positions with `_dist_from_end`.
        for k in eachindex(ixs)
            @test prof.e_bkpt[k] ≈ _dist_from_end(END, ixs[k].point) rtol=1e-9 atol=1e-3u"m"
        end

        # Column depth is Σ density × segment length, with the lengths taken from
        # the intersection points rather than from their recorded distances.
        seg = [norm((ixs[k].point - ixs[k-1].point).point) for k in 2:length(ixs)]
        X = cumsum([uconvert(u"g/cm^2", prof.ρ[k+1] * seg[k]) for k in eachindex(seg)])
        for k in eachindex(X)
            @test prof.Xcd[k+1] ≈ X[k] rtol=1e-9
        end

        # The two maps invert each other at every breakpoint and mid-segment.
        mids = [(prof.e_bkpt[k-1] + prof.e_bkpt[k]) / 2 for k in 2:length(ixs)]
        for e in [prof.e_bkpt; mids]
            @test _e_of_Xcd(prof, _Xcd_of_e(prof, e)) ≈ e rtol=1e-9 atol=1e-3u"m"
        end
        for f in (0.0, 1e-6, 1e-3, 0.1, 0.5, 0.9, 1.0)
            X = f * prof.Xcd_total
            @test _Xcd_of_e(prof, _e_of_Xcd(prof, X)) ≈ X rtol=1e-9 atol=1e-3u"g/cm^2"
        end
    end

    @testset "propagate_through_the_earth!: ν_τ" begin
        reset_propagation_anomalies!()
        nu = Particle(ParticleType(16), 3e8u"GeV", last(ixs_mid).point, d_mid)
        kinds, violations, finals = _run_chains(nu, ixs_mid, prem, bvh, 1:100)

        # At most one final per chain, every macro-step within its contract, and
        # each run reproducible from its seed (see `_run_chains`).
        @test all(length.(finals) .<= 1)
        @test isempty(violations)
        @test all(f -> all(q -> abs(Int(q.pdg)) in (15, 16), f), finals)

        # The seeds reach every branch a ν_τ chain has at this energy.
        @test :nu_to_edge in kinds       # an uninteracted ν_τ is moved to its stop
        @test :nc in kinds
        @test :cc in kinds
        @test :regenerated in kinds      # τ decays short of its box → ν_τ
        # The ν_τ stops at λ/100 (≈ 6 km here), well short of the τ boxes (≈ 100 km),
        # so a τ from a CC between the two is born inside its own box and is a final.
        @test :lepton_in_box in kinds
        @test any(f -> !isempty(f) && f[1].pdg == ParticleType(16), finals)
        @test isempty(propagation_anomalies())
    end

    @testset "Leptons at or near rest are not handed to PROPOSAL" begin
        # TauRunner's CC energy floor is 1 GeV, not the lepton mass, so a CC with y ≈ 1
        # can make a τ just below or just above its rest energy, where PROPOSAL throws
        # ("Root must be bracketed") or returns NaN energies. These stop without PROPOSAL.
        END = first(ixs_mid).point
        revd = reverse(d_mid)
        pos = 1.0u"km" * revd + END                       # in the rock, 1 km before END
        # One threshold, 1.1 × the rest energy, for injection and the propagation stage.
        m_τ = uconvert(u"GeV", TamboSim.particle_mass(ParticleType(15)) * TamboSim.speedoflight^2)
        @test TamboSim._near_rest(Particle(ParticleType(15), 1.09 * m_τ, pos, d_mid))
        @test !TamboSim._near_rest(Particle(ParticleType(15), 1.11 * m_τ, pos, d_mid))
        for (pdg, E) in ((15, 1.0u"GeV"), (15, 1.7768u"GeV"), (15, 1.78u"GeV"),
                         (13, 0.1u"GeV"), (13, 0.107u"GeV"))
            p = Particle(ParticleType(pdg), E, pos, d_mid)
            for deep in (false, true)
                losses, _, secs, fs, why = _run_proposal_segments(p, prem, bvh; deep)
                @test why == :at_rest
                @test isempty(losses) && isempty(secs)
                @test fs === p
            end
            @test isempty(proposal_propagate(p, prem, bvh, 1)[3])
        end

        # In the loop, a near-rest τ ends its chain, and is counted.
        reset_propagation_anomalies!()
        prof = _build_column_depth_profile(ixs_mid, prem, revd)
        r = _charged_macrostep(Particle(ParticleType(15), 1.78u"GeV", 10.0u"km" * revd + END, d_mid),
                               prof, END, prem, bvh, Random.MersenneTwister(1))
        @test r.final === nothing && isempty(r.pushes)
        @test r.ended == TamboSim.INJECTION_ABSORBED
        @test get(propagation_anomalies(), :lepton_at_rest, 0) == 1

        # Just above the guard a τ goes to PROPOSAL and decays with finite products.
        for s in 1:20
            PP.set_random_seed(Int32(s))
            _, _, secs, _, why = _run_proposal_segments(Particle(ParticleType(15), 2.5u"GeV", pos, d_mid),
                                                        prem, bvh; deep = true)
            @test why == :decayed
            @test all(q -> isfinite(ustrip(u"GeV", q.energy)), secs)
        end
    end

    @testset "Non-finite values fail loudly" begin
        prof = _build_column_depth_profile(ixs_mid, prem, reverse(d_mid))
        @test_throws ErrorException _e_of_Xcd(prof, NaN * u"g/cm^2")
        @test_throws ErrorException _Xcd_of_e(prof, NaN * u"m")
        nu = Particle(ParticleType(16), NaN * u"GeV", last(ixs_mid).point, d_mid)
        @test_throws ErrorException _neutrino_macrostep(nu, prof, first(ixs_mid).point, reverse(d_mid),
                                                         TamboSim._tr_xs[], Random.MersenneTwister(1))
    end

    @testset "Forcing covers the rest of the track from the ν's stop" begin
        END = first(ixs_mid).point
        revd = reverse(d_mid)
        E = 3e7u"GeV"                     # τ box (10 km) below λ/100 (15 km): the τ box sets the stop
        nu0 = Particle(ParticleType(16), E, last(ixs_mid).point, d_mid)
        tr_p = TR.Particle(TR.ParticleType(16), ustrip(u"eV", E), 0.0, TamboSim._tr_xs[])
        prof = _build_column_depth_profile(ixs_mid, prem, revd)
        stop_e = _e_of_Xcd(prof, _neutrino_stop(nu0, tr_p, prof))   # where the ν_τ stops: τ box at E_ν
        nu = Particle(ParticleType(16), E, stop_e * revd + END, d_mid, 1.0e-3u"s")
        eout = 0.5 * E
        box_out = particle_vacuum_range(ParticleType(15), eout)        # the τ box at E_out, forced before
        @test box_out < stop_e

        rng = Random.MersenneTwister(11)
        forced = [force_interaction_vertex(nu, prof, END, cs, d_mid, rng; eout, sigma_tot = 1e-40u"cm^2")
                  for _ in 1:2000]
        ds = [_dist_from_end(END, f[1].position) for f in forced]
        @test all(0.0u"m" .<= ds .<= stop_e + 1e-6u"m")
        # Forcing over the τ box at E_out never put a vertex past box_out; the stretch from
        # there to the stop (about half of it here) is now covered as well.
        @test count(>(box_out), ds) / length(ds) > 0.3
        # The forced column depth runs from END to the stop, read off the neutrino's
        # own profile; each vertex carries the profile's density where it lies.
        @test all(f -> f[2] == forced[1][2], forced)
        @test forced[1][2] ≈ _Xcd_of_e(prof, stop_e) rtol=1e-12
        @test all(f -> f[3] == _density_at(prof, _dist_from_end(END, f[1].position)), forced)
        # The lepton's clock starts at the vertex, whatever the neutrino's time.
        @test all(f -> f[1].time == 0.0u"s", forced)

        # With a real σ_tot the vertex is drawn at attenuation depth m_N / σ_tot, so the
        # same random state gives the same vertex through `_vertex_column_depth`.
        for σ in (_total_cross_section(nu), 1e-29u"cm^2")
            λ = uconvert(u"g/cm^2", TamboSim.ISOSCALAR_NUCLEON_MASS / σ)
            f = force_interaction_vertex(nu, prof, END, cs, d_mid, Random.MersenneTwister(5);
                                         eout, sigma_tot = σ)
            x = _vertex_column_depth(f[2], λ, Random.MersenneTwister(5))
            @test _dist_from_end(END, f[1].position) ≈ _e_of_Xcd(prof, x) rtol=1e-9
        end
        # A strongly absorbed neutrino (λ ≈ 6 % of the forced column depth) interacts
        # mostly where it enters the forced region, at its stop.
        strong = [force_interaction_vertex(nu, prof, END, cs, d_mid, rng; eout, sigma_tot = 1e-29u"cm^2")
                  for _ in 1:2000]
        @test count(f -> _dist_from_end(END, f[1].position) > stop_e / 2, strong) / 2000 > 0.9

        @test_throws ErrorException force_interaction_vertex(Particle(ParticleType(16), E, END, d_mid),
                                                             prof, END, cs, d_mid, rng; eout,
                                                             sigma_tot = 1e-40u"cm^2")

        # At 1 EeV the stop is the λ/100 cap, far inside the τ box, and the forcing
        # covers exactly the stretch from there to END.
        E9 = 1e9u"GeV"
        tr9 = TR.Particle(TR.ParticleType(16), ustrip(u"eV", E9), 0.0, TamboSim._tr_xs[])
        X9 = _neutrino_stop(Particle(ParticleType(16), E9, last(ixs_mid).point, d_mid), tr9, prof)
        @test X9 ≈ TamboSim._interaction_column_depth(tr9) / 100 rtol=1e-12
        stop9 = _e_of_Xcd(prof, X9)
        @test stop9 < particle_vacuum_range(ParticleType(15), 0.5 * E9) / 10
        nu9 = Particle(ParticleType(16), E9, stop9 * revd + END, d_mid)
        forced9 = [force_interaction_vertex(nu9, prof, END, cs, d_mid, rng; eout = 0.5 * E9,
                                            sigma_tot = 1e-40u"cm^2") for _ in 1:500]
        @test all(f -> _dist_from_end(END, f[1].position) <= stop9 + 1e-6u"m", forced9)
        @test forced9[1][2] ≈ X9 rtol=1e-9
    end

    @testset "An injected forced point carries the cross sections it was drawn with" begin
        # σ_tot places the vertex and sets the weight: it must be the stopped neutrino's
        # own CC + NC cross section, never 0 (the linear fallback of old files).
        trxs = TamboSim._tr_xs[]
        Random.seed!(31)
        n = 0
        for _ in 1:2000
            istate, cstate, fstate, wp = inject_neutrino_event(16, prem, bvh, cs, d_frame["detector_region"],
                                                               as, pl, detector_props; tr_seed = rand(UInt32))
            wp isa TamboSim.ForcedNeutrinoInteractionPoint || continue
            n += 1
            Eν = ustrip(u"eV", cstate.energy)
            @test wp.sigma_tot > 0.0u"cm^2"
            @test wp.sigma_tot ≈ _total_cross_section(cstate) rtol=1e-12
            @test wp.sigma ≈ TamboSim._tr_area(TR.total_cross_section(trxs, Eν, TamboSim._nutype(cstate.pdg), :CC)) rtol=1e-12
            @test wp.E == istate.energy
            @test abs(Int(fstate.pdg)) == 15 && fstate.energy < cstate.energy
            @test fstate.time == 0.0u"s"   # the lepton's clock starts at the vertex
            n == 20 && break
        end
        @test n == 20
    end

    @testset "Neutrinos that stop below TauRunner's table are not forced" begin
        low = UnitfulPowerLawSampler(1.0, 200.0u"GeV", 900.0u"GeV")
        Random.seed!(77)
        n_nu = 0
        for _ in 1:300
            istate, cstate, fstate, wp = inject_neutrino_event(16, prem, bvh, cs, d_frame["detector_region"],
                                                               as, low, detector_props; tr_seed = rand(UInt32))
            isnan(ustrip(u"GeV", cstate.energy)) && continue
            TamboSim._is_neutrino(cstate.pdg) || continue
            n_nu += 1
            @test wp === nothing
            @test isnan(ustrip(u"GeV", fstate.energy))
            # Coded, and the initial state keeps what was drawn.
            @test istate.id == TamboSim.INJECTION_BELOW_THRESHOLD
            @test 200.0u"GeV" <= istate.energy <= 900.0u"GeV"
            @test istate.pdg == cstate.pdg
        end
        @test n_nu > 50
    end

    @testset "Charged-lepton macrostep stops at its box edge" begin
        END = first(ixs_mid).point
        revd = reverse(d_mid)
        at(pdg, E, e) = Particle(ParticleType(pdg), E, e * revd + END, d_mid)
        dist(q) = _dist_from_end(END, q.position)
        prof = _build_column_depth_profile(ixs_mid, prem, revd)

        # A tau just outside its box is carried to the edge by capped transport
        # and is a final state there, having lost energy on the way.
        box = _lepton_box_length(at(15, 1e8u"GeV", 0.0u"m"), prof)
        tau = at(15, 1e8u"GeV", box + 50.0u"m")
        PP.set_random_seed(Int32(1))
        r = _charged_macrostep(tau, prof, END, prem, bvh, Random.MersenneTwister(1))
        @test r.final !== nothing
        @test isempty(r.pushes)
        @test r.ended == 0
        @test r.final.pdg == tau.pdg
        @test dist(r.final) ≈ box atol=1e-3u"m"
        @test r.final.energy < tau.energy

        # Inside its box it is a final state as it stands.
        inside = at(15, 1e8u"GeV", box - 50.0u"m")
        r = _charged_macrostep(inside, prof, END, prem, bvh, Random.MersenneTwister(1))
        @test r.final === inside
        @test isempty(r.pushes)

        # Far outside its box it decays first and hands on its ν_τ, placed at the
        # decay vertex: between its start and its box edge.
        box = _lepton_box_length(at(15, 1e6u"GeV", 0.0u"m"), prof)
        tau = at(15, 1e6u"GeV", box + 5.0u"km")
        PP.set_random_seed(Int32(1))
        r = _charged_macrostep(tau, prof, END, prem, bvh, Random.MersenneTwister(1))
        @test r.final === nothing
        @test length(r.pushes) == 1
        @test r.pushes[1].pdg == ParticleType(16)
        @test box < dist(r.pushes[1]) < dist(tau)
        @test r.pushes[1].energy < tau.energy

        # A muon's box is its rock range as a column depth, turned into a length along
        # the neutrino's profile; it too stops at the edge.
        box = _lepton_box_length(at(13, 1e6u"GeV", 0.0u"m"), prof)
        @test box == _e_of_Xcd(prof, _muon_box(ParticleType(13), 1e6u"GeV"))
        mu = at(13, 1e6u"GeV", box + 50.0u"m")
        PP.set_random_seed(Int32(1))
        r = _charged_macrostep(mu, prof, END, prem, bvh, Random.MersenneTwister(1))
        @test r.final !== nothing
        @test r.final.pdg == mu.pdg
        @test dist(r.final) ≈ box atol=1e-3u"m"

        # A muon that ranges out short of its box is absorbed: no final, no ν_μ.
        box = _lepton_box_length(at(13, 10.0u"GeV", 0.0u"m"), prof)
        mu = at(13, 10.0u"GeV", box + 5.0u"km")
        PP.set_random_seed(Int32(1))
        r = _charged_macrostep(mu, prof, END, prem, bvh, Random.MersenneTwister(1))
        @test r.final === nothing
        @test isempty(r.pushes)
        @test r.ended == TamboSim.INJECTION_ABSORBED

        # A lepton whose own ray crosses nothing (here: beyond the Earth, heading
        # away from it) cannot reach its box: a trace mismatch, counted.
        reset_propagation_anomalies!()
        lost = Particle(ParticleType(15), 1e6u"GeV", 2.0e4u"km" * revd + END, revd)
        r = _charged_macrostep(lost, prof, END, prem, bvh, Random.MersenneTwister(1))
        @test r.final === nothing && isempty(r.pushes)
        @test r.ended == TamboSim.INJECTION_TRACE_MISMATCH
        @test propagation_anomalies() == Dict(:no_medium => 1)
        reset_propagation_anomalies!()
    end

    @testset "Regenerated ν_τ follows the polarized τ-decay spectrum" begin
        pos = first(ixs_mid).point
        for (τ, ν) in ((15, 16), (-15, -16))
            tau = Particle(ParticleType(τ), 1e8u"GeV", pos, d_mid, 2.0u"s")
            rng = Random.MersenneTwister(7)
            nus = [TamboSim._regenerated_tau_neutrino(tau, rng) for _ in 1:20_000]
            @test all(nu -> nu.pdg == ParticleType(ν), nus)
            @test all(nu -> nu.position == tau.position && nu.direction == tau.direction &&
                            nu.time == tau.time, nus)
            z = [ustrip(NoUnits, nu.energy / tau.energy) for nu in nus]
            @test all(x -> 0 < x < 1, z)
            # TauRunner's spectrum for a left-handed τ⁻ (right-handed τ⁺) has ⟨z⟩ ≈ 0.39;
            # PROPOSAL's unpolarized decay, which this replaced, gives ≈ 0.31.
            @test 0.38 < mean(z) < 0.41
        end
        # Drawn from the chain's own rng, so a seeded chain is reproducible.
        tau = Particle(ParticleType(15), 1e8u"GeV", pos, d_mid)
        @test TamboSim._regenerated_tau_neutrino(tau, Random.MersenneTwister(3)).energy ==
              TamboSim._regenerated_tau_neutrino(tau, Random.MersenneTwister(3)).energy

        # Through _charged_macrostep: a τ that decays before its box hands on a ν_τ
        # with z = E_ν/E_τ-at-decay from that spectrum, over many decays.
        END = first(ixs_mid).point
        revd = reverse(d_mid)
        E0 = 1e6u"GeV"
        prof = _build_column_depth_profile(ixs_mid, prem, revd)
        start = _lepton_box_length(Particle(ParticleType(15), E0, END, d_mid), prof) + 5.0u"km"
        rng = Random.MersenneTwister(11)
        PP.set_random_seed(Int32(11))
        frac = Float64[]
        for _ in 1:2000
            r = _charged_macrostep(Particle(ParticleType(15), E0, start * revd + END, d_mid), prof, END, prem, bvh, rng)
            length(r.pushes) == 1 && push!(frac, ustrip(NoUnits, r.pushes[1].energy / E0))
        end
        @test length(frac) == 2000          # γcτ ≈ 50 m at 1 PeV: every τ decays long before its box
        # Barely any energy is lost first, so E_ν/E0 ≈ z: ≈ 0.39 ± 0.006 here, ≈ 0.31 unpolarized.
        @test 0.35 < mean(frac) < 0.43
    end

    @testset "propagate_through_the_earth!: ν_μ and ν_e" begin
        reset_propagation_anomalies!()

        # ν_μ on a chord about two muon boxes long. The ν_μ stops at the largest μ
        # box it can make, so a CC muon is born outside its box and is either
        # carried to the edge or ranged out.
        numu = Particle(ParticleType(14), 1e10u"GeV", last(ixs_short).point, d_short)
        kinds, violations, finals = _run_chains(numu, ixs_short, prem, bvh, 1:100)
        @test isempty(violations)
        @test all(length.(finals) .<= 1)
        @test all(f -> all(q -> abs(Int(q.pdg)) in (13, 14), f), finals)
        @test :nu_to_edge in kinds
        @test :nc in kinds
        @test :cc in kinds
        @test :lepton_to_edge in kinds   # a μ final at the μ box edge
        @test :lepton_in_box ∉ kinds
        @test :lepton_killed in kinds    # μ ranged out: the chain ends empty
        @test any(f -> !isempty(f) && f[1].pdg == ParticleType(13), finals)
        @test any(isempty, finals)

        # ν_e: TauRunner marks the CC electron dead, so a CC ends the chain with
        # no final state and no charged lepton is ever handed on.
        nue = Particle(ParticleType(12), 1e10u"GeV", last(ixs_mid).point, d_mid)
        kinds_e, violations, finals_e = _run_chains(nue, ixs_mid, prem, bvh, 1:20)
        @test isempty(violations)
        @test :nu_killed in kinds_e
        @test :cc ∉ kinds_e
        @test any(isempty, finals_e)
        @test all(f -> all(q -> q.pdg == ParticleType(12), f), finals_e)

        # Killed and ranged-out chains are ordinary absorption, not anomalies.
        @test isempty(propagation_anomalies())
    end

    @testset "A hair short of the cap is :reached_cap" begin
        # A muon just inside the mountain on the detector side: its forward ray
        # crosses rock, the valley, and rock again before the segments run out.
        END = first(ixs_deep).point
        mu = Particle(ParticleType(13), 1e7u"GeV", 500.0u"m" * reverse(d_deep) + END, d_deep)
        total = last(intersect_all(prem, bvh, Ray(mu))).distance
        travelled(fs) = norm((fs.position - mu.position).point)

        # Cap 0.5 m past the last segment, as when the injection trace and this
        # lepton's forward trace disagree by a hair. Every segment runs in full,
        # none is capped, and the stepper still reports the cap as reached.
        PP.set_random_seed(Int32(7))
        _, _, _, near, near_reason = _run_proposal_segments(mu, prem, bvh;
            max_distance=total + 0.5 * _SEGMENT_CAP_TOL, deep=true)
        @test near_reason == :reached_cap
        @test travelled(near) ≈ total atol=1e-3u"m"   # stopped short of the cap

        # Beyond the tolerance the same transport is exhaustion again.
        PP.set_random_seed(Int32(7))
        _, _, _, far, far_reason = _run_proposal_segments(mu, prem, bvh;
            max_distance=total + 2 * _SEGMENT_CAP_TOL, deep=true)
        @test far_reason == :exited
        @test _same_particle(far, near)   # only the label differs
    end

    @testset "PROPOSAL transport selects propagators by medium" begin
        lazy = TamboSim._lazy_propagator_cache
        rounded(m) = round(ustrip(u"g/cm^3", m.density); digits = 2)
        END = first(ixs_deep).point

        # A muon at the deepest point of a long chord, capped inside its layer, so
        # exactly one segment of mantle rock is propagated.
        L = last(ixs_deep).distance - first(ixs_deep).distance
        mu = Particle(ParticleType(13), 1e6u"GeV", (L / 2) * reverse(d_deep) + END, d_deep)
        fx = intersect_all(prem, bvh, Ray(mu))
        m_shell = first(segment_media(mu.position, fx, mu.direction, prem))
        @test m_shell.density > 3.3u"g/cm^3"   # mantle, nothing like crustal rock
        @test fx[1].distance > 1.0u"km"        # the cap falls inside that segment

        for deep in (true, false)
            empty!(lazy)
            PP.set_random_seed(Int32(11))
            _, _, _, fs, reason = _run_proposal_segments(mu, prem, bvh; max_distance=1.0u"km", deep)
            @test reason == :reached_cap
            # The call built the one propagator for that rock's density, with its cuts...
            @test Set(keys(lazy)) == Set([(deep, 13, "StandardRock", rounded(m_shell))])
            # ...and used it: the same seed through it by hand gives the same muon,
            # and through a nominal-density one it does not.
            function by_hand(m)
                PP.set_random_seed(Int32(11))
                dir = mu.direction.point
                st = PP.ParticleState(PP.PARTICLE_TYPE_MUMINUS, 0.0, 0.0, 0.0, dir[1], dir[2], dir[3],
                                      ustrip(u"MeV", mu.energy); time=0.0, propagated_distance=0.0)
                res = PP.propagate(_propagator(13, m; deep), st; max_distance=1e5, min_energy=0.0)
                return PP.get_energy(PP.get_final_state(res)) * u"MeV"
            end
            @test fs.energy ≈ by_hand(m_shell) rtol=1e-12
            @test !(fs.energy ≈ by_hand(STANDARD_ROCK))
        end

        # Near the detector the ray alternates rock and valley air: rock takes the
        # density of TauRunner's Earth at its depth (standard rock in the terrain and
        # the 3 km under it, PREM below), and air keeps its nominal density.
        mu = Particle(ParticleType(13), 1e7u"GeV", 500.0u"m" * reverse(d_deep) + END, d_deep)
        fx = intersect_all(prem, bvh, Ray(mu))
        media = segment_media(mu.position, fx, mu.direction, prem)
        @test any(==(AIR), media)
        @test any(==(STANDARD_ROCK), media)
        lazy_key(m) = TamboSim.is_nominal(m) ? (true, 13, m.name, ustrip(u"g/cm^3", m.density)) :
                                               (true, 13, m.name, rounded(m))
        empty!(lazy)
        PP.set_random_seed(Int32(3))
        _, _, _, _, reason = _run_proposal_segments(mu, prem, bvh; deep=true)
        @test reason == :exited           # every segment was propagated
        @test Set(keys(lazy)) == Set(lazy_key.(media))
        # With the config's cuts, the nominal media come from init_proposal's propagators.
        empty!(lazy)
        PP.set_random_seed(Int32(3))
        _run_proposal_segments(mu, prem, bvh)
        @test Set(keys(lazy)) == Set((false, 13, m.name, rounded(m)) for m in media if !TamboSim.is_nominal(m))
    end
end
