"""
The media a ray crosses: one model for every step of neutrino injection.

The Earth is TauRunner's (`_tr_earth`): PREM up to the top of its solid Earth at
6368 km, then 3 km of standard rock up to 6371 km in place of PREM's ocean. The
terrain mesh rises out of that top layer and decides where the ground ends: a
segment of a ray is air where the mesh puts it above ground, and rock otherwise,
at the density of TauRunner's Earth averaged along it. So rock is standard rock
in the terrain and the 3 km under it, including terrain above 6371 km, and PREM
below.

The neutrino's column depth (`_build_column_depth_profile`), the forced vertex,
the boxes and the charged leptons' PROPOSAL transport (`_run_proposal_segments`)
all read their media from [`segment_media`](@ref).
"""

const AIR_DENSITY = 1.205e-3 * u"g"/u"cm"^3
const ROCK_DENSITY = 2.65 * u"g"/u"cm"^3

"""
    Medium(name, density)

What a stretch of a ray is made of: a PROPOSAL medium `name` (`"StandardRock"` or
`"Air"`), which sets the composition, and a density. Air and the terrain's rock
are at their nominal densities ([`AIR`](@ref), [`STANDARD_ROCK`](@ref)); rock in
PREM has standard rock's composition at PREM's density.
"""
struct Medium
    name::String
    density::typeof(1.0u"g/cm^3")
end

"Air at its nominal density."
const AIR = Medium("Air", AIR_DENSITY)
"Standard rock at its nominal density: the terrain, and the top 3 km of the Earth model."
const STANDARD_ROCK = Medium("StandardRock", ROCK_DENSITY)

"Whether a medium is at its PROPOSAL medium's nominal density."
is_nominal(m::Medium) = m == AIR || m == STANDARD_ROCK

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
    _segment_is_air(ix, d) -> Bool

Whether the stretch of a ray along `d` that ends at the intersection `ix` is air:
the ray meets a terrain triangle from above there, entering the ground. A stretch
that ends at a sphere is inside the Earth model.
"""
_segment_is_air(ix, d) = ix isa TriangleIntersection && dot(d, ix.normal) < 0

# Gauss–Legendre rule on [-1, 1] for the average density along a segment. A segment
# lies within one layer of the Earth model (the geometry has a sphere at every layer
# boundary), where the density is a smooth function of the position: 8 points give
# the average to well below 1e-6.
const _GL_NODES, _GL_WEIGHTS = QuadGK.gauss(8)

"Rock between the points `a` and `b`: TauRunner's Earth density averaged along the segment."
function _rock_between(a, b, center, R_m, earth)
    s = 0.0
    for (x, w) in zip(_GL_NODES, _GL_WEIGHTS)
        p = (a + b) / 2 + (b - a) * (x / 2)
        r = clamp(ustrip(u"m", norm(p - center)) / R_m, 0.0, 1.0)
        s += w * TR.get_density(earth, r)
    end
    ρ = s / 2 / TR.units.DENSITY_CONV * u"g/cm^3"
    return isapprox(ρ, ROCK_DENSITY; rtol = 1e-12) ? STANDARD_ROCK : Medium("StandardRock", ρ)
end

"""
    segment_media(origin, ixs, d, prem; earth = _tr_earth[]) -> Vector{Medium}

The medium of each stretch of the ray from `origin` along `d` through the
intersections `ixs` (sorted by distance): element `k` is the stretch from `ixs[k-1]`
(from `origin` for `k = 1`) to `ixs[k]`. Air where the terrain mesh puts the
stretch above ground; otherwise rock at TauRunner's Earth density averaged along
it (see the notes at the top of this file).
"""
function segment_media(origin::Coordinate, ixs, d::Direction, prem; earth = _tr_earth[])
    center, R_m = _tr_earth_frame(earth, prem)
    media = Vector{Medium}(undef, length(ixs))
    a = origin.point
    for (k, ix) in enumerate(ixs)
        b = ix.point.point
        media[k] = _segment_is_air(ix, d) ? AIR : _rock_between(a, b, center.point, R_m, earth)
        a = b
    end
    return media
end

"""
    compute_lengths(ixs::AbstractVector{Intersection{T}}) -> Vector{Quantity{T,ldim,typeof(u"m")}}

Length of each stretch of a ray through the intersections `ixs` (sorted by
distance): element `k` runs from `ixs[k-1]` (from the ray's origin for `k = 1`)
to `ixs[k]`.
"""
function compute_lengths(
    ixs::I
) where {T<:Real, I<:AbstractVector{Intersection{T}}}
    prv, lengths = 0.0u"m", Vector{Quantity{T,ldim,typeof(u"m")}}(undef, length(ixs))
    for (idx, ix) in enumerate(ixs)
        lengths[idx] = ix.distance - prv
        prv = ix.distance
    end
    return lengths
end
