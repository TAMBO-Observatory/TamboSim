using Test
using Unitful
using LinearAlgebra
using StaticArrays
using Rotations
using Distributions
using StatsBase
using Random
using ProgressMeter

using TamboSim

import TamboSim: CoordinateSystem, ecefcoordinates, Coordinate, Direction,
              Triangle, Sphere, Plane, OBB, Ray,
              AABB, BVHNode, BVHTree,
              normal, area, centroid, longlat_to_cart, cart_to_longlat, sph_to_cart, cart_to_sph,
              find_intersect, find_intersection, intersect_all,
              UnitfulPowerLawSampler, UniformAngularSampler, pl_norm, probability,
              Frame,
              Particle, FitStatus, ParticleShape,
              reverse,
              TauMinus, TauPlus, NuTau, NuTauBar, Gamma,
              Intersection, SphereIntersection, TriangleIntersection,
              StochasticLoss,
              is_proposal_available, init_proposal,
              compute_rotation, validate_triangle,
              particle_mass, particle_speed, lorentz_gamma, particle_vacuum_range

if !@isdefined(__TAMBOSIM_TEST_SETUP_LOADED__)
    const __TAMBOSIM_TEST_SETUP_LOADED__ = true
    const ldim = Unitful.𝐋
    const tdim = Unitful.𝐓
    const edim = Unitful.𝐋^2 * Unitful.𝐌 * Unitful.𝐓^-2
    const mdim = Unitful.𝐌
    const speedoflight = 299_792_458.0u"m/s"

    # Checks a `m["provenance"][prefix]["tambosim"]` stamp against the loaded
    # package, which may be a git clone or a copy installed by Pkg (no `.git`).
    function check_tambosim_provenance(p)
        @test p["version"] == string(pkgversion(TamboSim))
        hash = TamboSim.get_git_commit_hash(pkgdir(TamboSim))
        if hash === nothing
            @test p["git_hash"] === nothing
            @test p["git_tag"] === nothing
            @test p["dirty"] === nothing
            # The active manifest identifies the install when it describes this
            # copy (a [sources] or registry dependency), and not under Pkg.test.
            for k in ("tree_hash", "repo_rev", "repo_url")
                @test p[k] === nothing || p[k] isa String
            end
        else
            @test p["git_hash"] == hash && length(hash) == 40
            @test p["dirty"] isa Bool
            # A clone is loaded by path (test/Project.toml) or as the active
            # project itself (CI), so there is no Pkg install to describe.
            @test p["tree_hash"] === nothing
            @test p["repo_rev"] === nothing
            @test p["repo_url"] === nothing
        end
    end
end
