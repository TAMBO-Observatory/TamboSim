"""
    _vertex_column_depth(X, λ, rng) -> Quantity{g/cm^2}

Column depth from END of a forced vertex in a forced region of column depth `X`.
With an infinite attenuation depth `λ`, uniform in [0, X]. Otherwise as in nature:
the neutrino enters the forced region at its far end (its stop) and is absorbed as
it crosses it, so the vertex lies at depth s into the region with density
∝ exp(−s/λ) on [0, X].
"""
function _vertex_column_depth(X, λ, rng)
    x = ustrip(u"g/cm^2", X)
    isinf(λ) && return rand(rng, Uniform(0, x)) * u"g/cm^2"
    l = ustrip(u"g/cm^2", λ)
    s = -l * log1p(rand(rng) * expm1(-x / l))
    return clamp(x - s, 0.0, x) * u"g/cm^2"
end
