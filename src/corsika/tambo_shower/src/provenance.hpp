// Commits this tambo_shower binary was built from. The definitions live in a
// file generated on every build (cmake/provenance.cpp.in), so a new commit
// recompiles only that small file, not tambo_shower.cpp.
#pragma once

namespace tambo_shower_provenance {
  // Git commit of the CORSIKA source tree this binary was built against.
  extern char const* const corsika_git_hash;
  // 1: tracked files modified, 0: clean, -1: unknown.
  extern int const corsika_dirty;
  // Git commit of the TamboSim repository holding tambo_shower's source.
  extern char const* const tambo_shower_git_hash;
  extern int const tambo_shower_dirty;
} // namespace tambo_shower_provenance
