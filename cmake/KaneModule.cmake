# SPDX-License-Identifier: BSD-2-Clause
#
# kane_swift_module(<target> MODULE <Name> SOURCES <file>... [INCLUDES <dir>...])
#
# An object library holding one Swift module of the kernel tier, and the checks that
# every such module must pass. Declaring a module any other way skips them.
function(kane_swift_module target)
  cmake_parse_arguments(PARSE_ARGV 1 arg "" "MODULE" "SOURCES;INCLUDES")
  add_library(${target} OBJECT ${arg_SOURCES})
  set_target_properties(${target} PROPERTIES Swift_MODULE_NAME ${arg_MODULE})
  target_include_directories(${target} PRIVATE ${arg_INCLUDES})

  list(TRANSFORM arg_SOURCES PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/" OUTPUT_VARIABLE sources)
  file(GLOB_RECURSE headers CONFIGURE_DEPENDS ${arg_INCLUDES}/*.h ${arg_INCLUDES}/module.modulemap)
  set(stamp "${CMAKE_CURRENT_BINARY_DIR}/${target}.boxed-errors")
  add_custom_command(OUTPUT "${stamp}"
    COMMAND ${CMAKE_COMMAND} "-DSWIFTC=${CMAKE_Swift_COMPILER}" "-DTRIPLE=${KANE_SWIFT_TRIPLE}"
      "-DFLAGS=${CMAKE_Swift_FLAGS}" "-DINCLUDES=${arg_INCLUDES}" "-DSOURCES=${sources}"
      "-DSTAMP=${stamp}" -P "${PROJECT_SOURCE_DIR}/cmake/CheckBoxedErrors.cmake"
    DEPENDS ${sources} ${headers} "${PROJECT_SOURCE_DIR}/cmake/CheckBoxedErrors.cmake"
    COMMENT "Checking ${arg_MODULE} for boxed errors" VERBATIM)
  add_custom_target(${target}-boxed-errors DEPENDS "${stamp}")
  add_dependencies(${target} ${target}-boxed-errors)
endfunction()
