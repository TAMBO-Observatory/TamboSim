"""
PROPOSAL.jl interface for TAMBO

This module interfaces with the Julia PROPOSAL.jl package for charged lepton
propagation through matter.
"""

import PROPOSAL as PP
using JSON3

# Check if PROPOSAL library is available
const _proposal_available = Ref(false)
const _proposal_initialized = Ref(false)

# Propagators with the cuts of `init_proposal`'s config, one per lepton and medium at
# its nominal density, built by `init_proposal`.
const _propagator_cache = Dict{Tuple{Int, String}, Any}()

# Every other propagator `_propagator` hands out, built on first use: those with the
# deep leg's cuts, and those for rock at PREM's density. Keyed by
# (deep, lepton_id, medium name, density in g/cm³). Interpolation tables depend only
# on the medium's composition and the cuts, so only the first propagator per medium
# and set of cuts builds tables; the rest take ~0.1 s each. Lazy also means
# `init_proposal` does not need TauRunner's Earth to exist yet.
const _lazy_propagator_cache = Dict{Tuple{Bool, Int, String, Float64}, Any}()

# The deep leg of neutrino injection, which carries charged leptons through the
# Earth toward their box, uses coarse energy-scaling cuts (absolute e_cut disabled,
# v_cut = 1e-3, matching TauRunner).
const _DEEP_ECUT = -1      # GeV; negative => absolute cut disabled (v_cut governs)
const _DEEP_VCUT = 1e-3
const _DEEP_CONT_RAND = true

# The cuts and cross-section parametrizations of `init_proposal`'s config, for the
# propagators built later.
const _config_cuts = Ref{Any}(nothing)
const _init_cross_sections = Ref{Any}(nothing)

"""
    PROPOSAL_DENSITY_DIGITS = 2

Densities of rock in PREM are rounded to this many decimals in g/cm³ (to 0.01 g/cm³)
before a propagator is built for them, so the number of propagators stays bounded.
"""
const PROPOSAL_DENSITY_DIGITS = 2

"""
    _propagator(lepton_id, medium::Medium; deep = false) -> propagator

PROPOSAL propagator for `lepton_id` in `medium`: with the cuts of `init_proposal`'s
config, or with the deep leg's coarse cuts if `deep`. PROPOSAL's medium is
`medium.name`, which sets the composition, at the density `medium.density`
(rounded to `PROPOSAL_DENSITY_DIGITS` decimals for rock in PREM).
"""
function _propagator(lepton_id::Int, m::Medium; deep::Bool = false)
    !deep && is_nominal(m) && return _propagator_cache[(lepton_id, m.name)]
    ρ = ustrip(u"g/cm^3", m.density)
    is_nominal(m) || (ρ = round(ρ; digits = PROPOSAL_DENSITY_DIGITS))
    return get!(_lazy_propagator_cache, (deep, lepton_id, m.name, ρ)) do
        ecut, vcut, cont = deep ? (_DEEP_ECUT, _DEEP_VCUT, _DEEP_CONT_RAND) : _config_cuts[]
        path = generate_config(lepton_id, m.name, ecut, vcut, cont;
                               cross_sections = _init_cross_sections[], mass_density = ρ)
        create_propagator(lepton_id, path)
    end
end

# Config file paths (generated at runtime)
const _config_dir = Ref{String}("")

"""
    PROPOSAL_CONFIG_KEYS

Every key the `[proposal]` table may hold: `seed`, read by
[`proposal_propagation!`](@ref), and the settings [`init_proposal`](@ref)
reads. [`check_proposal_config`](@ref) warns about any other key.
"""
const PROPOSAL_CONFIG_KEYS = (
    "seed", "tablespath", "ecut", "vcut", "do_continuous",
    "brems_parametrization", "brems_lpm", "epair_parametrization", "epair_lpm",
    "ioniz_parametrization", "photo_parametrization", "photo_shadow",
)

"""
    check_proposal_config(config::AbstractDict) -> nothing

Warn about every key of the `[proposal]` table `config` that is not in
[`PROPOSAL_CONFIG_KEYS`](@ref); those keys are ignored, and become an error in
TamboSim 2.0. [`proposal_propagation!`](@ref) and [`init_proposal`](@ref) call
it before doing anything else.
"""
check_proposal_config(config::AbstractDict) =
    _check_config_keys("[proposal]", config, PROPOSAL_CONFIG_KEYS)

"""
    init_proposal(config)

Initializes the PROPOSAL.jl library and pre-computes propagator objects.
Any key not in [`PROPOSAL_CONFIG_KEYS`](@ref) is ignored with a warning.

# Arguments
- `config`: A dictionary containing configuration parameters:
  - `tablespath`: Path for interpolation tables (used for config file storage)
  - `ecut`: Energy cut in GeV (default: 0.5)
  - `vcut`: Velocity cut fraction (default: 0.05)
  - `do_continuous`: Whether to use continuous randomization (default: true)
  - `brems_parametrization`: Bremsstrahlung parametrization (default: "KelnerKokoulinPetrukhin")
  - `brems_lpm`: Enable LPM effect for bremsstrahlung (default: true)
  - `epair_parametrization`: Pair production parametrization (default: "KelnerKokoulinPetrukhin")
  - `epair_lpm`: Enable LPM effect for pair production (default: true)
  - `ioniz_parametrization`: Ionization parametrization (default: "BetheBlochRossi")
  - `photo_parametrization`: Photonuclear parametrization (default: "AbramowiczLevinLevyMaor97")
  - `photo_shadow`: Photonuclear shadow effect (default: "ButkevichMikheyev")
"""
function init_proposal(config)
    check_proposal_config(config)
    # Check if PROPOSAL library is available
    if !PP.is_library_available()
        @warn """
        PROPOSAL.jl library not available. Charged lepton propagation will not work.
        See PROPOSAL.jl documentation for installation instructions.
        """
        _proposal_available[] = false
        return
    end

    _proposal_available[] = true

    # Set tables directory.
    _config_dir[] = get(config, "tablespath", joinpath(get(ENV, "TAMBO_DATA_PATH", tempdir()), "proposal_tables"))
    mkpath(_config_dir[])
    PP.set_tables_path(_config_dir[])

    # Generate and cache propagators for all particle types and media
    pdg_lepton_ids = [11, 13, 15, -11, -13, -15]
    media = ["Air", "StandardRock"]

    ecut = get(config, "ecut", 0.5)  # GeV
    vcut = get(config, "vcut", 0.05)
    do_continuous = get(config, "do_continuous", true)

    brems_param = get(config, "brems_parametrization", "KelnerKokoulinPetrukhin")
    brems_lpm = get(config, "brems_lpm", true)
    epair_param = get(config, "epair_parametrization", "KelnerKokoulinPetrukhin")
    epair_lpm = get(config, "epair_lpm", true)
    ioniz_param = get(config, "ioniz_parametrization", "BetheBlochRossi")
    photo_param = get(config, "photo_parametrization", "AbramowiczLevinLevyMaor97")
    photo_shadow = get(config, "photo_shadow", "ButkevichMikheyev")

    cross_sections = Dict(
        "brems" => Dict("parametrization" => brems_param, "lpm" => brems_lpm),
        "epair" => Dict("parametrization" => epair_param, "lpm" => epair_lpm),
        "ioniz" => Dict("parametrization" => ioniz_param),
        "photo" => Dict("parametrization" => photo_param, "shadow" => photo_shadow)
    )

    # The other propagators are built on demand by `_propagator`; stash what they
    # need. Clear their cache so a re-init cannot serve propagators built with a
    # previous call's cuts or cross sections.
    _config_cuts[] = (ecut, vcut, do_continuous)
    _init_cross_sections[] = cross_sections
    empty!(_lazy_propagator_cache)

    for lepton_id in pdg_lepton_ids
        for medium in media
            config_path = generate_config(lepton_id, medium, ecut, vcut, do_continuous; cross_sections=cross_sections)
            propagator = create_propagator(lepton_id, config_path)
            _propagator_cache[(lepton_id, medium)] = propagator
        end
    end

    _proposal_initialized[] = true
end

"""
    generate_config(lepton_id, medium, ecut, vcut, do_continuous; cross_sections=nothing,
                    mass_density=nothing) -> String

Generates a PROPOSAL configuration JSON file for the given parameters.

`mass_density` (g/cm³), when given, is written as a homogeneous
`density_distribution` override on the sector, so the medium supplies the
composition while the density comes from the caller. This is how rock in PREM,
whose density is nothing like StandardRock's nominal 2.65 g/cm³, is represented,
as TauRunner's own `generate_sphere_config` does.
Interpolation tables depend on composition and cuts but not on this override, so
overridden propagators reuse the tables built for the nominal one.

# Returns
- Path to the generated configuration file.
"""
function generate_config(
    lepton_id::Int, medium::String, ecut::Real, vcut::Real, do_continuous::Bool;
    cross_sections=nothing, mass_density=nothing
)
    # Map medium name to PROPOSAL format
    medium_name = lowercase(medium)
    if medium_name == "standardrock"
        medium_name = "standardrock"
    elseif medium_name == "air"
        medium_name = "air"
    end

    sector = Dict{String,Any}(
        "medium" => medium_name,
        "geometries" => [
            Dict(
                "hierarchy" => 0,
                "shape" => "sphere",
                "origin" => [0, 0, 0],
                "outer_radius" => 1e20
            )
        ]
    )

    if mass_density !== nothing
        sector["density_distribution"] =
            Dict("type" => "homogeneous", "mass_density" => Float64(mass_density))
    end

    config = Dict(
        "global" => Dict(
            "cuts" => Dict(
                "e_cut" => ecut < 0 ? 1e18 : ecut * 1000,  # Convert GeV to MeV; negative means continuous only (use large value)
                "v_cut" => vcut,
                "cont_rand" => do_continuous
            ),
            "tablesdir" => _config_dir[]
        ),
        "sectors" => [sector]
    )

    if cross_sections !== nothing
        config["CrossSections"] = cross_sections
    end

    # Write config to a temp dir (not _config_dir[], which may be read-only), shared
    # by every job on the machine. The filename carries a hash of the whole config,
    # so two configs that differ in anything (cuts, density, cross sections, tables
    # directory) never share a path; and the file is written under another name and
    # moved into place, so a job never reads one half-written by another.
    json = JSON3.write(config)
    config_path = joinpath(tempdir(), "proposal_config_$(pdg_to_name(lepton_id))_$(medium)_" *
                                      "$(string(hash(json), base = 16)).json")
    if !isfile(config_path)
        tmp, io = mktemp(tempdir())
        write(io, json)
        close(io)
        chmod(tmp, 0o644)   # mktemp makes it 0600; other users' jobs on the node read it too
        # Before Julia 1.12, `mv(...; force = true)` deletes an existing destination
        # before renaming, so a job could find the file missing in between; a plain
        # rename replaces it atomically.
        if VERSION < v"1.12"
            Base.Filesystem.rename(tmp, config_path)
        else
            mv(tmp, config_path; force = true)
        end
    end
    return config_path
end

"""
    pdg_to_name(pdg_id) -> String

Converts a PDG ID to a particle name string.
"""
function pdg_to_name(pdg_id::Int)
    names = Dict(
        11 => "eminus",
        -11 => "eplus",
        13 => "muminus",
        -13 => "muplus",
        15 => "tauminus",
        -15 => "tauplus"
    )
    return get(names, pdg_id, "unknown")
end

"""
    create_propagator(lepton_id, config_path)

Creates a PROPOSAL propagator for the given particle type.
"""
function create_propagator(lepton_id::Int, config_path::String)
    if lepton_id == 11
        return PP.create_propagator_eminus(config_path)
    elseif lepton_id == -11
        return PP.create_propagator_eplus(config_path)
    elseif lepton_id == 13
        return PP.create_propagator_muminus(config_path)
    elseif lepton_id == -13
        return PP.create_propagator_muplus(config_path)
    elseif lepton_id == 15
        return PP.create_propagator_tauminus(config_path)
    elseif lepton_id == -15
        return PP.create_propagator_tauplus(config_path)
    else
        error("Unknown lepton PDG ID: $lepton_id")
    end
end

"""
    pdg_to_proposal_type(pdg_id) -> Int

Converts a PDG ID to a PROPOSAL particle type constant.
"""
function pdg_to_proposal_type(pdg_id::Int)
    type_map = Dict(
        11 => PP.PARTICLE_TYPE_EMINUS,
        -11 => PP.PARTICLE_TYPE_EPLUS,
        13 => PP.PARTICLE_TYPE_MUMINUS,
        -13 => PP.PARTICLE_TYPE_MUPLUS,
        15 => PP.PARTICLE_TYPE_TAUMINUS,
        -15 => PP.PARTICLE_TYPE_TAUPLUS
    )
    return get(type_map, pdg_id, PP.PARTICLE_TYPE_NONE)
end

"""
    is_proposal_available() -> Bool

Returns whether the PROPOSAL library is available and initialized.
"""
is_proposal_available() = _proposal_available[] && _proposal_initialized[]

include("loss.jl")
include("propagation.jl")
include("utilities.jl")
