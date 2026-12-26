# SPDX-License-Identifier: BSD-2-Clause
#
# kane_swift_module(<target> MODULE <Name> LAYER <number> SOURCES <file>... [INCLUDES <dir>...] [IMPORTS <target>...]
#                   [C_IMPORTS <module>...] [DEPENDS <file>...] [FEATURES <name>...])
#
# An object library holding one Swift module of the kernel tier, and the checks that
# every such module must pass. Declaring a module any other way skips them.
# LAYER is that of docs/architecture.md: 0 for the foundation, 7 for the image.
# IMPORTS names the Swift modules it may import, from its own layer or below: no other one
# is found. C_IMPORTS names the C modules. Those that an import needs for itself are found
# too, so `./kb build` refuses any that is not named here.
# FEATURES names experimental features of Swift beyond those in toolchain.cmake.
# DEPENDS names files that stand for headers deeper inside INCLUDES than its own level.
function(kane_swift_module target)
  cmake_parse_arguments(PARSE_ARGV 1 arg "" "MODULE;LAYER" "SOURCES;INCLUDES;IMPORTS;C_IMPORTS;DEPENDS;FEATURES")
  if(NOT arg_LAYER MATCHES "^[0-7]$")
    message(FATAL_ERROR "${target}: LAYER is a number from 0 to 7 (docs/architecture.md)")
  endif()
  set(import_names)
  set(import_modules)
  set(headers)
  list(TRANSFORM arg_FEATURES PREPEND "-enable-experimental-feature " OUTPUT_VARIABLE features)
  list(JOIN features " " features)
  add_library(${target} OBJECT ${arg_SOURCES})
  set(includes ${arg_INCLUDES})
  foreach(import IN LISTS arg_IMPORTS)
    if(NOT TARGET ${import})
      message(FATAL_ERROR "${target} imports ${import}, which is not a module declared before it")
    endif()
    get_target_property(import_layer ${import} KANE_LAYER)
    if(import_layer GREATER arg_LAYER)
      message(FATAL_ERROR "${target} is in layer ${arg_LAYER} and imports ${import}, "
        "which is above it, in layer ${import_layer} (docs/architecture.md, Rules between layers)")
    endif()
    get_target_property(import_name ${import} Swift_MODULE_NAME)
    list(APPEND import_names ${import_name})
    list(APPEND import_modules "${PROJECT_BINARY_DIR}/modules/${import}/${import_name}.swiftmodule")
    get_target_property(import_includes ${import} KANE_INCLUDES)
    list(APPEND includes "${PROJECT_BINARY_DIR}/modules/${import}" ${import_includes})
    get_target_property(import_depends ${import} KANE_DEPENDS)
    list(APPEND arg_DEPENDS ${import_depends})
    get_target_property(import_headers ${import} KANE_HEADERS)
    list(APPEND headers ${import_headers})
    add_dependencies(${target} ${import})
  endforeach()
  list(REMOVE_DUPLICATES includes)
  # A directory for each module, so that only the imports named here are on the search path.
  set_target_properties(${target} PROPERTIES Swift_MODULE_NAME ${arg_MODULE}
    Swift_MODULE_DIRECTORY "${PROJECT_BINARY_DIR}/modules/${target}" KANE_INCLUDES "${includes}"
    KANE_DEPENDS "${arg_DEPENDS}" KANE_LAYER ${arg_LAYER})
  target_include_directories(${target} PRIVATE ${includes})
  if(features)
    target_compile_options(${target} PRIVATE "SHELL:${features}")
  endif()

  list(TRANSFORM arg_SOURCES PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/" OUTPUT_VARIABLE sources)
  # For the checks of the source, which `./kb build` makes (tools/Sources/KBCore/SourceChecks.swift).
  list(JOIN sources " " source_words)
  list(JOIN import_names " " import_words)
  list(JOIN arg_C_IMPORTS " " c_words)
  set_property(GLOBAL APPEND_STRING PROPERTY KANE_MODULES
    "${arg_MODULE}\t${arg_LAYER}\t${import_words}\t${c_words}\t${source_words}\n")
  list(APPEND headers ${arg_DEPENDS})
  foreach(dir IN LISTS arg_INCLUDES)
    file(GLOB found CONFIGURE_DEPENDS "${dir}/*.h" "${dir}/module.modulemap")
    list(APPEND headers ${found})
  endforeach()
  list(REMOVE_DUPLICATES headers)
  set_target_properties(${target} PROPERTIES KANE_HEADERS "${headers}")
  # The compiler does not tell Ninja which C headers a module read, and CMake ignores
  # OBJECT_DEPENDS for Swift. So each module has an empty source that is newer than its
  # headers and those of its imports, and is compiled as a whole when that changes.
  set(changed "${CMAKE_CURRENT_BINARY_DIR}/${target}-headers.swift")
  add_custom_command(OUTPUT "${changed}" COMMAND ${CMAKE_COMMAND} -E touch "${changed}"
    DEPENDS ${headers} COMMENT "The headers of ${arg_MODULE}" VERBATIM)
  target_sources(${target} PRIVATE "${changed}")
  set(stamp "${CMAKE_CURRENT_BINARY_DIR}/${target}.checked")
  # The code of a module has that of its imports in it, so it is checked again when one of
  # their module files changes. To name the target of an import only orders the two.
  add_custom_command(OUTPUT "${stamp}"
    COMMAND ${CMAKE_COMMAND} "-DSWIFTC=${CMAKE_Swift_COMPILER}" "-DTRIPLE=${KANE_SWIFT_TRIPLE}"
      "-DFLAGS=${CMAKE_Swift_FLAGS} ${features} -module-name ${arg_MODULE}" "-DINCLUDES=${includes}"
      "-DSOURCES=${sources}" "-DSTAMP=${stamp}" -P "${PROJECT_SOURCE_DIR}/cmake/CheckModule.cmake"
    DEPENDS ${sources} ${headers} ${arg_IMPORTS} ${import_modules} "${PROJECT_SOURCE_DIR}/cmake/CheckModule.cmake"
      "${PROJECT_SOURCE_DIR}/cmake/CheckBoxedErrors.cmake" "${PROJECT_SOURCE_DIR}/cmake/CheckForbiddenCode.cmake"
    COMMENT "Checking ${arg_MODULE} for code the kernel may not contain" VERBATIM)
  add_custom_target(${target}-checks DEPENDS "${stamp}")
  add_dependencies(${target} ${target}-checks)
endfunction()

# Writes the table of all modules. Called once, after the last of them.
function(kane_write_modules)
  get_property(modules GLOBAL PROPERTY KANE_MODULES)
  file(WRITE "${PROJECT_BINARY_DIR}/modules.tsv" "${modules}")
endfunction()
