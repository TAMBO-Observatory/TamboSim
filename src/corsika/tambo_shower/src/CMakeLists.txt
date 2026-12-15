cmake_minimum_required(VERSION 3.14)
project(tambo_shower CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# Default to the local corsika_upstream build tree.
# Override with -Dcorsika_DIR=/path/to/corsikaConfig.cmake dir.
# Dependencies (CLI11, Boost, etc.) are managed by Conan; pass the toolchain:
#   cmake -S . -B build \
#     -DCMAKE_TOOLCHAIN_FILE=$HOME/research/corsika/build/conan_toolchain.cmake
if(NOT DEFINED corsika_DIR)
  set(corsika_DIR "$ENV{HOME}/research/corsika_upstream/build"
      CACHE PATH "Directory containing corsikaConfig.cmake")
endif()

find_package(corsika REQUIRED)

option(WITH_FLUKA "Use FLUKA as the low-energy hadronic model instead of UrQMD" OFF)

add_executable(tambo_shower tambo_shower.cpp)
target_link_libraries(tambo_shower PRIVATE CORSIKA8::CORSIKA8)

# Vendored header-only TOML parser used to read site files; see
# external/tomlplusplus/README.md.
target_include_directories(tambo_shower PRIVATE external/tomlplusplus)

if(WITH_FLUKA)
  target_compile_definitions(tambo_shower PRIVATE WITH_FLUKA)
endif()

# Provenance: every shower records the CORSIKA and tambo_shower commits this
# binary was built from (provenance.yaml). The CORSIKA source tree is read from
# corsika_DIR's CMakeCache.txt when corsika_DIR is a build tree; an install
# tree does not know its source, so pass -DCORSIKA_SOURCE_DIR then.
set(CORSIKA_SOURCE_DIR "" CACHE PATH "CORSIKA 8 source checkout, for recording its git commit")
if(NOT CORSIKA_SOURCE_DIR AND EXISTS "${corsika_DIR}/CMakeCache.txt")
  load_cache("${corsika_DIR}" READ_WITH_PREFIX _c8_ corsika_SOURCE_DIR)
  set(CORSIKA_SOURCE_DIR "${_c8_corsika_SOURCE_DIR}" CACHE PATH
      "CORSIKA 8 source checkout, for recording its git commit" FORCE)
endif()
if(CORSIKA_SOURCE_DIR)
  message(STATUS "Recording CORSIKA commit from: ${CORSIKA_SOURCE_DIR}")
else()
  message(WARNING "CORSIKA_SOURCE_DIR is not set, so showers will record the "
                  "CORSIKA commit as unknown. Pass -DCORSIKA_SOURCE_DIR=<checkout>.")
endif()

# tambo_shower compiles the CORSIKA headers in the install tree, while the
# commit is read from the source checkout. provenance.cmake compares the two so
# that an install left behind by a moved checkout is caught. A build tree
# compiles the checkout's own headers, so there is no install to compare.
set(CORSIKA_INCLUDE_DIR "")
if(NOT EXISTS "${corsika_DIR}/CMakeCache.txt")
  get_filename_component(CORSIKA_INCLUDE_DIR "${corsika_DIR}/../../../include" ABSOLUTE)
endif()

# A target with no output file runs on every build, so the recorded commits
# follow the source trees even when CMake is not re-run.
find_package(Git QUIET)
add_custom_target(tambo_shower_provenance
  COMMAND ${CMAKE_COMMAND}
          -DGIT_EXECUTABLE=${GIT_EXECUTABLE}
          -DCORSIKA_SOURCE_DIR=${CORSIKA_SOURCE_DIR}
          -DCORSIKA_INCLUDE_DIR=${CORSIKA_INCLUDE_DIR}
          -DTAMBO_SHOWER_SOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}
          -DTEMPLATE=${CMAKE_CURRENT_SOURCE_DIR}/cmake/provenance.cpp.in
          -DOUTPUT=${CMAKE_CURRENT_BINARY_DIR}/generated/provenance.cpp
          -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/provenance.cmake
  BYPRODUCTS ${CMAKE_CURRENT_BINARY_DIR}/generated/provenance.cpp
  COMMENT "Recording CORSIKA and tambo_shower git commits")
# The commits go in their own small translation unit, so a new commit
# recompiles that file and relinks, not tambo_shower.cpp.
set_source_files_properties(${CMAKE_CURRENT_BINARY_DIR}/generated/provenance.cpp
                            PROPERTIES GENERATED TRUE)
target_sources(tambo_shower PRIVATE ${CMAKE_CURRENT_BINARY_DIR}/generated/provenance.cpp)
target_include_directories(tambo_shower PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
add_dependencies(tambo_shower tambo_shower_provenance)

# Embed the GCC runtime lib directory so the binary runs without loading any
# compiler module.  The path is derived from the compiler itself so it works
# across different GCC module versions and installation prefixes.
execute_process(
  COMMAND ${CMAKE_CXX_COMPILER} -print-file-name=libstdc++.so
  OUTPUT_VARIABLE _GCC_STDCXX_LIB
  OUTPUT_STRIP_TRAILING_WHITESPACE
)
# Resolve symlinks / ".." components using CMake's native REALPATH mode
get_filename_component(_GCC_STDCXX_REAL "${_GCC_STDCXX_LIB}" REALPATH)
get_filename_component(_GCC_LIB_DIR "${_GCC_STDCXX_REAL}" DIRECTORY)
message(STATUS "Embedding GCC runtime rpath: ${_GCC_LIB_DIR}")

set_target_properties(tambo_shower PROPERTIES
  BUILD_RPATH   "${corsika_DIR};${_GCC_LIB_DIR}"
  INSTALL_RPATH "$ORIGIN/../lib/corsika;${_GCC_LIB_DIR}"
)

install(TARGETS tambo_shower DESTINATION bin)
