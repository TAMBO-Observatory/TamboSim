# Writes provenance.cpp: the git commit and dirty state of the CORSIKA source
# tree and of tambo_shower's own source, as of this build. Run on every build
# (see CMakeLists.txt) so an in-place CORSIKA rebuild is never mislabeled.
#
# Inputs (-D): GIT_EXECUTABLE, CORSIKA_SOURCE_DIR, CORSIKA_INCLUDE_DIR,
#              TAMBO_SHOWER_SOURCE_DIR, TEMPLATE, OUTPUT.

# Sets <prefix>_HASH to the commit at HEAD and <prefix>_DIRTY to 1/0 (tracked
# files modified or not), or "unknown"/-1 when the tree cannot be read.
# Untracked files are ignored: stray patches or build outputs in a checkout
# do not change what gets compiled. safe.directory=* lets git read a checkout
# owned by another user, such as the shared CORSIKA one on FASRC, which git
# otherwise refuses ("dubious ownership"); both commands only read. That check
# exists because a checkout's own config can make git run commands, and
# core.fsmonitor is one that `git status` runs, so it is switched off here.
# Given on the command line, both reach the git processes run in submodules too.
function(git_state dir pathspec prefix)
  set(${prefix}_HASH "unknown" PARENT_SCOPE)
  set(${prefix}_DIRTY -1 PARENT_SCOPE)
  if(NOT GIT_EXECUTABLE OR NOT dir OR NOT IS_DIRECTORY "${dir}")
    return()
  endif()
  execute_process(
    COMMAND "${GIT_EXECUTABLE}" -c safe.directory=* -c core.fsmonitor=false -C "${dir}" rev-parse HEAD
    OUTPUT_VARIABLE hash RESULT_VARIABLE rc
    OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
  if(NOT rc EQUAL 0)
    return()
  endif()
  set(${prefix}_HASH "${hash}" PARENT_SCOPE)
  execute_process(
    COMMAND "${GIT_EXECUTABLE}" -c safe.directory=* -c core.fsmonitor=false -C "${dir}" status --porcelain --untracked-files=no -- ${pathspec}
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

# Sets CORSIKA_INSTALL_MATCHES to 1 when every installed CORSIKA header that
# has a copy in the source checkout is identical to it, 0 when any differs, and
# -1 when there is no install tree to compare (a build tree) or nothing could
# be compared. tambo_shower compiles the installed headers but records the
# checkout's commit, so a checkout moved without re-running `make install`
# would otherwise be recorded as code the binary does not contain. Headers
# that CORSIKA's build generates or copies from externals have no copy in the
# checkout and are skipped.
set(CORSIKA_INSTALL_MATCHES -1)
if(CORSIKA_INCLUDE_DIR AND IS_DIRECTORY "${CORSIKA_INCLUDE_DIR}/corsika"
   AND CORSIKA_SOURCE_DIR AND IS_DIRECTORY "${CORSIKA_SOURCE_DIR}/corsika")
  set(_compared 0)
  set(_differ "")
  # <installed include dir>:<its source dir in the checkout>
  foreach(_pair "corsika:corsika" "corsika_modules:modules")
    string(REPLACE ":" ";" _pair "${_pair}")
    list(GET _pair 0 _inst)
    list(GET _pair 1 _src)
    file(GLOB_RECURSE _headers RELATIVE "${CORSIKA_INCLUDE_DIR}/${_inst}"
         "${CORSIKA_INCLUDE_DIR}/${_inst}/*")
    foreach(_rel IN LISTS _headers)
      set(_copy "${CORSIKA_SOURCE_DIR}/${_src}/${_rel}")
      if(NOT EXISTS "${_copy}")
        continue()
      endif()
      math(EXPR _compared "${_compared} + 1")
      file(SHA1 "${CORSIKA_INCLUDE_DIR}/${_inst}/${_rel}" _h_inst)
      file(SHA1 "${_copy}" _h_src)
      if(NOT _h_inst STREQUAL _h_src)
        list(APPEND _differ "${_inst}/${_rel}")
      endif()
    endforeach()
  endforeach()
  list(LENGTH _differ _ndiffer)
  if(_compared EQUAL 0)
    message(WARNING "No CORSIKA header in ${CORSIKA_INCLUDE_DIR} has a copy in "
                    "CORSIKA_SOURCE_DIR=${CORSIKA_SOURCE_DIR}; showers will record "
                    "install_matches as unknown.")
  elseif(_ndiffer EQUAL 0)
    set(CORSIKA_INSTALL_MATCHES 1)
  else()
    set(CORSIKA_INSTALL_MATCHES 0)
    list(SUBLIST _differ 0 5 _examples)
    list(JOIN _examples "\n  " _examples)
    message(WARNING "${_ndiffer} of ${_compared} installed CORSIKA headers in "
                    "${CORSIKA_INCLUDE_DIR} differ from the checkout at "
                    "${CORSIKA_SOURCE_DIR}, for example:\n  ${_examples}\n"
                    "Showers will record the checkout's commit, which this binary "
                    "does not match. Re-run `make install` in the CORSIKA build "
                    "directory, then rebuild tambo_shower.")
  endif()
endif()

# configure_file rewrites OUTPUT only when its content changes, so an
# unchanged state does not trigger a recompile or relink.
configure_file("${TEMPLATE}" "${OUTPUT}" @ONLY)
