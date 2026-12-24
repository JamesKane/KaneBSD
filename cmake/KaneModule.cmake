# SPDX-License-Identifier: BSD-2-Clause
#
# kane_swift_module(<target> MODULE <Name> SOURCES <file>... [INCLUDES <dir>...] [IMPORTS <target>...]
#                   [DEPENDS <file>...])
#
# An object library holding one Swift module of the kernel tier, and the checks that
# every such module must pass. Declaring a module any other way skips them.
# IMPORTS names the Swift modules it may import: no other one is found.
# DEPENDS names files that stand for headers deeper inside INCLUDES than its own level.
function(kane_swift_module target)
  cmake_parse_arguments(PARSE_ARGV 1 arg "" "MODULE" "SOURCES;INCLUDES;IMPORTS;DEPENDS")
  add_library(${target} OBJECT ${arg_SOURCES})
  set(includes ${arg_INCLUDES})
  foreach(import IN LISTS arg_IMPORTS)
    get_target_property(import_includes ${import} KANE_INCLUDES)
    list(APPEND includes "${PROJECT_BINARY_DIR}/modules/${import}" ${import_includes})
    get_target_property(import_depends ${import} KANE_DEPENDS)
    list(APPEND arg_DEPENDS ${import_depends})
    add_dependencies(${target} ${import})
  endforeach()
  list(REMOVE_DUPLICATES includes)
  # A directory for each module, so that only the imports named here are on the search path.
  set_target_properties(${target} PROPERTIES Swift_MODULE_NAME ${arg_MODULE}
    Swift_MODULE_DIRECTORY "${PROJECT_BINARY_DIR}/modules/${target}" KANE_INCLUDES "${includes}"
    KANE_DEPENDS "${arg_DEPENDS}")
  target_include_directories(${target} PRIVATE ${includes})

  list(TRANSFORM arg_SOURCES PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/" OUTPUT_VARIABLE sources)
  set(headers ${arg_DEPENDS})
  foreach(dir IN LISTS arg_INCLUDES)
    file(GLOB found CONFIGURE_DEPENDS "${dir}/*.h" "${dir}/module.modulemap")
    list(APPEND headers ${found})
  endforeach()
  # The compiler does not tell Ninja which C headers a module read.
  set_source_files_properties(${arg_SOURCES} PROPERTIES OBJECT_DEPENDS "${headers}")
  set(stamp "${CMAKE_CURRENT_BINARY_DIR}/${target}.boxed-errors")
  add_custom_command(OUTPUT "${stamp}"
    COMMAND ${CMAKE_COMMAND} "-DSWIFTC=${CMAKE_Swift_COMPILER}" "-DTRIPLE=${KANE_SWIFT_TRIPLE}"
      "-DFLAGS=${CMAKE_Swift_FLAGS} -module-name ${arg_MODULE}" "-DINCLUDES=${includes}"
      "-DSOURCES=${sources}" "-DSTAMP=${stamp}" -P "${PROJECT_SOURCE_DIR}/cmake/CheckBoxedErrors.cmake"
    DEPENDS ${sources} ${headers} ${arg_IMPORTS} "${PROJECT_SOURCE_DIR}/cmake/CheckBoxedErrors.cmake"
    COMMENT "Checking ${arg_MODULE} for boxed errors" VERBATIM)
  add_custom_target(${target}-boxed-errors DEPENDS "${stamp}")
  add_dependencies(${target} ${target}-boxed-errors)
endfunction()
