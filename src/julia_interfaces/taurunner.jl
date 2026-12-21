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

TauRunner's PREM ends at the top of the solid Earth, 6368 km; PREM proper adds a
3 km ocean on top, to 6371 km. Here those 3 km are rock at `ROCK_DENSITY`
instead, which puts the outer radius at 6371 km: TauRunner evaluates the PREM
polynomials at r / (outer radius), and they are defined in r / 6371 km. The
geometry's outer sphere must be at the same radius (see `_tr_earth_frame`).
"""
function tr_init()
    _tr_earth[] = TR.construct_earth(layers = [(3.0, ustrip(u"g/cm^3", ROCK_DENSITY))])

    # Create cross-sections using CSMS model
    _tr_xs[] = TR.CrossSections(TR.CSMS)

    _tr_initialized[] = true
end
