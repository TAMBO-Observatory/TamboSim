const AIR_DENSITY = 1.205e-3 * u"g"/u"cm"^3
const ROCK_DENSITY = 2.65 * u"g"/u"cm"^3

"""Isoscalar nucleon mass, (m_p + m_n)/2, as in the forced-event weight."""
const ISOSCALAR_NUCLEON_MASS = speedoflight^(-2) * (938.27208816u"MeV" + 939.5654133u"MeV") / 2

"""
    _vertex_column_depth(X, λ) -> Quantity{g/cm^2}

Column depth from END of a forced vertex in a box of column depth `X`. With an
infinite attenuation depth `λ`, uniform in [0, X]. Otherwise as in nature: the
neutrino enters the box at its far end and is absorbed as it crosses it, so the
vertex lies at depth s into the box with density ∝ exp(−s/λ) on [0, X].
"""
function _vertex_column_depth(X, λ)
    x = ustrip(u"g/cm^2", X)
    isinf(λ) && return rand(Uniform(0, x)) * u"g/cm^2"
    l = ustrip(u"g/cm^2", λ)
    s = -l * log1p(rand() * expm1(-x / l))
    return clamp(x - s, 0.0, x) * u"g/cm^2"
end

"""
    find_vertex_distance_by_distance(direction, distance, intersections;
                                     attenuation_depth = Inf * u"g/cm^2")
        -> (vertex_distance, region_column_depth, vertex_density)

Draws an interaction vertex in the region from END (`first(intersections)`) out to
`distance` along `direction`, with the segment densities of `compute_density`.

The vertex is drawn in column depth: uniformly over the region, or, with a finite
`attenuation_depth` (g/cm²), as the neutrino is absorbed while crossing the region
from its far end (see `_vertex_column_depth`).

# Returns
- the geometric distance from END to the vertex;
- the column depth of the whole region (END to `distance`), not up to the vertex;
- the density of the segment holding the vertex.
"""
function find_vertex_distance_by_distance(
    direction::Direction{T},
    distance::Quantity{T},
    intersections::I;
    attenuation_depth = Inf * u"g/cm^2"
) where {T<:Real, I<:AbstractVector{Intersection{T}}}

    densities = @views compute_density(intersections, direction)[2:end]
    distances = @views compute_lengths(intersections)[2:end]
    @assert length(densities)==length(distances)
    @assert !isempty(densities) "intersections must have at least 2 elements"
    d, cd = 0.0u"m", 0.0u"g/cm^2"
    for (dist, dens) in zip(distances, densities)
        if d + dist > distance
            cd += (distance - d) * dens
            break
        end
        cd += dist * dens
        d += dist
    end

    target_column_depth = _vertex_column_depth(cd, attenuation_depth)
    accrued_cd = 0.0u"g/cm^2"
    accrued_d = 0u"m"
    for (dist, dens) in zip(distances, densities)
        segment_cd = dist * dens
        if segment_cd + accrued_cd > target_column_depth
            accrued_d += (target_column_depth - accrued_cd) / dens
            return accrued_d, cd, dens
        end
        accrued_d += dist
        accrued_cd += segment_cd
    end
    # Fallback: return final position if loop completes (edge case)
    return accrued_d, cd, last(densities)
end

"""
    compute_density(ixs::AbstractVector{Intersection{T}}, d::Direction{T}) -> Vector{Quantity{T, mdim/ldim^3}}

Computes the material density for each segment defined by a sequence of intersections.

For `TriangleIntersection`s, the density (air or rock) is determined by whether the
triangle's normal faces towards or away from the given `direction`. For `SphereIntersection`s,
the density is assumed to be `ROCK_DENSITY`.

# Arguments
- `ixs::AbstractVector{Intersection{T}}`: A sorted list of `Intersection` objects, defining
  the points where a ray crosses material boundaries.
- `d::Direction{T}`: The direction of the ray's travel.

# Returns
- `Vector{Quantity{T, mdim/ldim^3}}`: A vector of densities for each segment between intersections.
"""
function compute_density(
    ixs::I,
    d::Direction{T}
) where {T<:Real,I<:AbstractVector{Intersection{T}}}
    densities = Vector{Quantity{T, mdim/ldim^3}}(undef, length(ixs))
    for (idx, ix) in enumerate(ixs)
        if isa(ix, TriangleIntersection)
            b = dot(d, ix.normal) < 0
            density = b ? AIR_DENSITY : ROCK_DENSITY
            densities[idx] = density
        elseif isa(ix, SphereIntersection)
            # This is not totally true, but I think it should be okay
            density = ROCK_DENSITY
            densities[idx] = density
        end
    end
    return densities
end

"""
    compute_lengths(ixs::AbstractVector{Intersection{T}}) -> Vector{Quantity{T,ldim,typeof(u"m")}}

Computes the physical length of each segment between a sequence of intersections.

Assuming `ixs` is sorted by `distance`, this function calculates the length of
each path segment from the previous intersection point to the current one.

# Arguments
- `ixs::AbstractVector{Intersection{T}}`: A sorted list of `Intersection` objects,
  where each intersection has a `distance` field.

# Returns
- `Vector{Quantity{T,ldim,typeof(u"m")}}`: A vector of lengths for each segment.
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
