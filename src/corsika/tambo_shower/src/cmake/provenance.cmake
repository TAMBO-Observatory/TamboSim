# Writes provenance.cpp: the git commit and dirty state of the CORSIKA source
# tree and of tambo_shower's own source, as of this build. Run on every build
# (see CMakeLists.txt) so an in-place CORSIKA rebuild is never mislabeled.
#
# Inputs (-D): GIT_EXECUTABLE, CORSIKA_SOURCE_DIR, TAMBO_SHOWER_SOURCE_DIR,
#              TEMPLATE, OUTPUT.

# Sets <prefix>_HASH to the commit at HEAD and <prefix>_DIRTY to 1/0 (tracked
# files modified or not), or "unknown"/-1 when the tree cannot be read.
# Untracked files are ignored: stray patches or build outputs in a checkout
# do not change what gets compiled. safe.directory=* lets git read a checkout
# owned by another user, such as the shared CORSIKA one on FASRC, which git
# otherwise refuses ("dubious ownership"); both commands only read. Given on
# the command line, it reaches the git processes run in submodules too.
function(git_state dir pathspec prefix)
  set(${prefix}_HASH "unknown" PARENT_SCOPE)
  set(${prefix}_DIRTY -1 PARENT_SCOPE)
  if(NOT GIT_EXECUTABLE OR NOT dir OR NOT IS_DIRECTORY "${dir}")
    return()
  endif()
  execute_process(
    COMMAND "${GIT_EXECUTABLE}" -c safe.directory=* -C "${dir}" rev-parse HEAD
    OUTPUT_VARIABLE hash RESULT_VARIABLE rc
    OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
  if(NOT rc EQUAL 0)
    return()
  endif()
  set(${prefix}_HASH "${hash}" PARENT_SCOPE)
  execute_process(
    COMMAND "${GIT_EXECUTABLE}" -c safe.directory=* -C "${dir}" status --porcelain --untracked-files=no -- ${pathspec}
    OUTPUT_VARIABLE status RESULT_VARIABLE rc ERROR_QUIET)
  if(rc EQUAL 0)
    if(status STREQUAL "")
      set(${prefix}_DIRTY 0 PARENT_SCOPE)
    else()
      set(${prefix}_DIRTY 1 PARENT_SCOPE)
    endif()
  endif()
endfunction()

# CORSIKA: the whole tree, submodules included. tambo_shower: only its own
# directory, since the rest of the TamboSim repo is not compiled into it.
git_state("${CORSIKA_SOURCE_DIR}" "." CORSIKA)
git_state("${TAMBO_SHOWER_SOURCE_DIR}" "." TAMBO_SHOWER)

# A set but unreadable CORSIKA_SOURCE_DIR (a typo, or not a git checkout)
# would otherwise record "unknown" without a word.
if(CORSIKA_SOURCE_DIR AND CORSIKA_HASH STREQUAL "unknown")
  message(WARNING "Could not read the git commit of CORSIKA_SOURCE_DIR="
                  "${CORSIKA_SOURCE_DIR}; showers will record it as unknown.")
endif()

# configure_file rewrites OUTPUT only when its content changes, so an
# unchanged state does not trigger a recompile or relink.
configure_file("${TEMPLATE}" "${OUTPUT}" @ONLY)
