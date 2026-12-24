include("testsetup.jl")
# TamboSim warns about any config key it does not recognize, and then ignores
# it: each stage checks the table it is given, and check_config checks a whole
# file. These tests cover the per-table key sets, that each stage warns before
# it does any work and then runs as though the key were absent, that a config
# no stage could run is still an error, and that every config tracked in the
# repo passes without a warning.

using TOML

# Own names, not test_run_corsika.jl's _TAMBOSIM_PATH / _GEOMETRY_PATH: this suite
# must also run alone (runtests.jl "Config Keys").
const _KEY_TEST_TAMBOSIM_PATH = get_tambosim_path()
const _KEY_TEST_GEOMETRY_PATH = joinpath(_KEY_TEST_TAMBOSIM_PATH, "resources", "geometry",
                                         "colca_valley_3000.jld2")

# Every tracked config. Not a readdir of resources/configuration_examples/:
# local checkouts keep untracked scratch configs there, many with retired keys.
const _SHIPPED_CONFIGS = ("tau_neutrino_cc.toml", "muon_neutrino_cc.toml",
                          "cosmic_ray_proton.toml", "atmospheric_muon.toml")
# The corsika_binary suite's own top-level keys (HARNESS_KEYS in
# test/corsika_binary/1_plan.jl).
const _HARNESS_KEYS = ("name", "description", "max_showers", "determinism_check", "baseline")

_shipped_config(f) =
    TOML.parsefile(joinpath(_KEY_TEST_TAMBOSIM_PATH, "resources", "configuration_examples", f))

# A valid CosmicRayInjection table (test_run_corsika.jl's helper is not loaded
# when this suite runs alone).
_key_test_cr_config() = Dict{String,Any}(
    "strategy" => "CosmicRayInjection", "seed" => 42, "nevent" => 2, "pdg" => 2212,
    "gamma" => 2.7, "emin" => 1e3, "emax" => 1e7,
    "thetamin" => 91.0, "thetamax" => 130.0, "phimin" => 0.0, "phimax" => 360.0,
    "altitude" => 50.0,
)

# A log-message pattern for @test_logs: every needle, literally and in order.
_has(needles...) = Regex(join(("\\Q$(n)\\E" for n in needles), ".*"), "s")

# The message of the ErrorException `f` throws, or `nothing` if it returns.
function _config_error(f)
    try
        f()
    catch e
        e isa ErrorException && return e.msg
        rethrow()
    end
    return nothing
end

_rejects(f, needles...) = (msg = _config_error(f);
                           !isnothing(msg) && all(n -> occursin(n, msg), needles))

function run_config_key_tests()
    @testset "tracked configs pass" begin
        test_tracked_configs_pass()
    end
    @testset "check_config" begin
        test_check_config_warns()
    end
    @testset "[injection]" begin
        test_injection_keys()
    end
    @testset "[proposal]" begin
        test_proposal_keys()
    end
end

function test_tracked_configs_pass()
    # No warning at all, not just no error.
    for f in _SHIPPED_CONFIGS
        @test isnothing(@test_logs TamboSim.check_config(_shipped_config(f)))
    end
    suite = joinpath(_KEY_TEST_TAMBOSIM_PATH, "test", "corsika_binary", "configs")
    for f in filter(endswith(".toml"), readdir(suite))
        cfg = TOML.parsefile(joinpath(suite, f))
        @test isnothing(@test_logs TamboSim.check_config(cfg; extra_keys=_HARNESS_KEYS))
    end
end

function test_check_config_warns()
    cfg = _shipped_config("tau_neutrino_cc.toml")   # NeutrinoInjection

    # An unknown top-level table warns, unless the caller declares it. The
    # warning says the key is ignored, and that 2.0 will reject it.
    bad = deepcopy(cfg)
    bad["detector"] = Dict{String,Any}()
    @test isnothing(@test_logs (:warn, _has("top level", "\"detector\"", "ignores them",
                                            "2.0", "Permitted keys")) TamboSim.check_config(bad))
    @test_logs TamboSim.check_config(bad; extra_keys=("detector",))

    bad = deepcopy(cfg)
    bad["geometry"]["gc_path"] = "gcd.jld2"
    @test_logs (:warn, _has("[geometry]", "\"gc_path\"")) TamboSim.check_config(bad)

    # Each stage table is checked as its stage would check it; `altitude` is
    # only read by CosmicRayInjection.
    for (section, key) in (("injection", "altitude"), ("proposal", "do_interpolate"),
                           ("corsika", "gammacut"))
        bad = deepcopy(cfg)
        bad[section][key] = 1
        @test_logs (:warn, _has("[$section]", repr(key))) TamboSim.check_config(bad)
    end

    # A config no stage could run is still an error.
    bad = deepcopy(cfg)
    bad["proposal"] = 1
    @test _rejects(() -> TamboSim.check_config(bad), "[proposal] must be a table")

    bad = deepcopy(cfg)
    delete!(bad["injection"], "strategy")
    @test _rejects(() -> TamboSim.check_config(bad), "missing `strategy`")

    # A caller that never injects (templates 4–6) needs no strategy, missing or
    # unknown; the table's keys are then checked against every strategy's.
    @test isnothing(@test_logs TamboSim.check_config(bad; inject=false))
    bad["injection"]["strategy"] = "GlashowInjection"
    @test _rejects(() -> TamboSim.check_config(bad), "unknown strategy")
    @test isnothing(@test_logs TamboSim.check_config(bad; inject=false))
    bad["injection"]["energy"] = 1
    @test_logs (:warn, _has("[injection]", "\"energy\"")) TamboSim.check_config(bad; inject=false)
    # A known strategy's own keys still apply.
    bad = deepcopy(cfg)
    bad["injection"]["A"] = 56
    @test_logs (:warn, _has("NeutrinoInjection", "\"A\"")) TamboSim.check_config(bad; inject=false)
end

function test_injection_keys()
    check = TamboSim.check_injection_config
    # A strategy accepts its own keys and warns about keys only another one reads.
    @test isnothing(@test_logs check(Dict("strategy" => "CosmicRayInjection", "A" => 56,
                                          "Z" => 26, "altitude" => 10.0), "CosmicRayInjection"))
    @test_logs (:warn, _has("CosmicRayInjection", "\"xs_location\"")) check(
        Dict("xs_location" => "xs.h5"), "CosmicRayInjection")
    @test_logs (:warn, _has("\"altitude\"")) check(Dict("altitude" => 10.0),
                                                    "MuonNeutrinoInjection")
    # An unknown strategy is still an error: no backend could run it.
    @test _rejects(() -> check(Dict{String,Any}(), "GlashowInjection"), "unknown strategy")

    # inject! warns, then injects exactly as it would without the key.
    cr = _key_test_cr_config()
    plain = load_frames(_KEY_TEST_GEOMETRY_PATH)
    inject!(plain, cr)
    extra = load_frames(_KEY_TEST_GEOMETRY_PATH)
    @test_logs (:warn, _has("\"pinecone\"")) match_mode=:any inject!(
        extra, merge(cr, Dict{String,Any}("pinecone" => 1)))
    energies(tf) = [q["injection_initial_state"].energy
                    for q in tf.q_frames if haskey(q, "injection_initial_state")]
    @test !isempty(energies(plain))
    @test energies(extra) == energies(plain)

    # inject_neutrinos! serves both neutrino strategies, and the warning names
    # the config's. Without `nevent` it then fails before injecting anything.
    for strategy in ("NeutrinoInjection", "MuonNeutrinoInjection")
        nu = merge(cr, Dict{String,Any}("strategy" => strategy))
        delete!(nu, "nevent")
        @test_logs (:warn, _has("(strategy \"$strategy\")", "\"altitude\"")) @test_throws(
            ErrorException, inject!(load_frames(_KEY_TEST_GEOMETRY_PATH), nu))
    end
end

function test_proposal_keys()
    check = TamboSim.check_proposal_config
    @test isnothing(@test_logs check(Dict("seed" => 1, "tablespath" => "tables",
                                          "ecut" => -1, "vcut" => 0.01,
                                          "do_continuous" => true)))
    # Retired keys still found in older configs.
    for key in ("do_interpolate", "track_progress")
        @test isnothing(@test_logs (:warn, _has("[proposal]", repr(key))) check(Dict(key => true)))
    end

    # A table and set of keys warns once per session, as build_corsika_argv
    # (once per job) and proposal_propagation! (then init_proposal) check the
    # same table repeatedly; a different set warns again.
    old = Dict("do_interpolate" => true)
    @test_logs (:warn, _has("\"do_interpolate\"")) (check(old); check(old))
    @test_logs (:warn, _has("\"do_interpolate\"")) (:warn, _has("\"track_progress\"")) (
        check(old); check(Dict("track_progress" => true)))

    # proposal_propagation! warns before it looks for (or stamps) an M frame:
    # these frames have none, so it then fails.
    frames = load_frames(_KEY_TEST_GEOMETRY_PATH)
    @test_logs (:warn, _has("\"do_interpolate\"")) @test_throws(
        ErrorException, proposal_propagation!(frames, Dict{String,Any}("do_interpolate" => true)))
end

if abspath(PROGRAM_FILE) == @__FILE__
    @testset "Config Keys" begin
        run_config_key_tests()
    end
end
