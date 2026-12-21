"""
TauRunner.jl setup for TAMBO

Builds and caches the TauRunner Earth model and cross sections that the
through-Earth propagation (`propagate_through_the_earth!`) and the forced
interaction use.
"""

import TauRunner as TR

# Module-level cached objects
const _tr_earth = Ref{Union{TR.SphericalBody, Nothing}}(nothing)
const _tr_xs = Ref{Union{TR.CrossSections, Nothing}}(nothing)
const _tr_initialized = Ref(false)

"""
    tr_init()

Builds the TauRunner Earth model (PREM) and the CSMS cross sections, and caches
them in `_tr_earth` and `_tr_xs`. Runs at package load.
"""
function tr_init()
    # Create Earth with PREM density model
    # Add extra rock layer on top for TAMBO elevation (~3km rock to sea level).
    # Density 2.6 g/cm³ matches TauRunner's PREM continental-crust value
    # (TauRunner/src/Bodies/Earth.jl, PREM_PARAMS continental crust entry) so the
    # extension is self-consistent with the layer below it. This is distinct
    # from TamboSim's ROCK_DENSITY = 2.65 g/cm³ (find_interaction_vertex.jl),
    # which is the standard-rock density used for in-rock vertex placement and the
    # PROPOSAL air/rock medium discriminant.
    _tr_earth[] = TR.construct_earth(layers=[(1, 2.6)])

    # Create cross-sections using CSMS model
    _tr_xs[] = TR.CrossSections(TR.CSMS)

    _tr_initialized[] = true
end
