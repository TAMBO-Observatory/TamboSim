const speedoflight = 299_792_458u"m" / u"s"
const MeVc2 = u"MeV"/speedoflight^2
"""Isoscalar nucleon mass, (m_p + m_n)/2: the target mass per nucleon in neutrino cross sections."""
const ISOSCALAR_NUCLEON_MASS = speedoflight^(-2) * (938.27208816u"MeV" + 939.5654133u"MeV") / 2
const GeVc2 = u"GeV"/speedoflight^2
const e = 1.602176634e-19 * u"C"

const ldim = Unitful.𝐋
const mdim = Unitful.𝐌
const tdim = Unitful.𝐓
const qdim = Unitful.𝐓 * Unitful.𝐈
const edim = Unitful.𝐌 * Unitful.𝐋^2 / Unitful.𝐓^2
