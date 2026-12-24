# SPDX-License-Identifier: BSD-2-Clause
#
# Refuses Swift that the kernel may not contain (docs/design/01-types.md, Tiers). Run with
# cmake -P, and with the variables of CheckBoxedErrors.cmake.
#
#   Reference counting: it does nothing for objects at kernel addresses, so they leak.
#   String, Array and other collections: they are built on it.
#   `any Protocol`: it can allocate.
#   Floating point: on amd64 it would silently become x87 instructions.
#   A global that is made at its first use: an interrupt that arrives during that use, and
#   needs the same global, waits for ever.
#
# What is left of these is known only after optimising, and the object no longer shows it:
# the runtime's functions are often inlined. So the optimised SIL is searched.
separate_arguments(flags UNIX_COMMAND "${FLAGS}")
set(includes)
foreach(dir IN LISTS INCLUDES)
  list(APPEND includes -I "${dir}")
endforeach()
execute_process(
  COMMAND "${SWIFTC}" -target ${TRIPLE} ${flags} ${includes} -Osize -wmo -emit-sil
    -Xllvm -sil-print-debuginfo ${SOURCES} -o -
  OUTPUT_VARIABLE sil ERROR_VARIABLE errors RESULT_VARIABLE result)
if(NOT result EQUAL 0)
  message(FATAL_ERROR "The compiler failed before the check could run:\n${errors}")
endif()

set(_counting "(alloc_ref|alloc_ref_dynamic|alloc_box|strong_retain|strong_release|retain_value|release_value|partial_apply) ")
set(_existential "(init_existential_[a-z]+|alloc_existential_box) ")
set(_collection "[$](String|Array<|ContiguousArray<|Dictionary<|Set<)")
set(_floating "Builtin.FPIEEE")
set(_once "builtin \"once\"")
# Lists split at ';' and join at '[', so both go before the text is cut into lines.
string(REGEX REPLACE "[][;]" " " sil "${sil}")
string(REGEX MATCHALL "\nsil [^\n]*|\n[^\n]*(${_counting}|${_existential}|${_collection}|${_floating}|${_once})[^\n]*" lines "${sil}")
set(places)
set(function "")
foreach(line IN LISTS lines)
  if(line MATCHES "^\nsil ")
    string(REGEX MATCH "@[^ ]+" function "${line}")
  endif()
  # The standard library and its runtime, which are copied into every module. What the
  # kernel uses of them is seen in our functions, and CheckLinked.cmake sees what is linked.
  if(function MATCHES "^@([$]e[sS]|swift_)")
    continue()
  endif()
  if(line MATCHES "${_once}")
    set(what "uses a global that is made at its first use")
  elseif(line MATCHES "${_collection}")
    set(what "uses ${CMAKE_MATCH_1}")
    string(REPLACE "<" "" what "${what}")
  elseif(line MATCHES "${_floating}")
    set(what "uses floating point")
  elseif(line MATCHES "partial_apply .*on_stack")
    continue()  # a closure that does not outlive the call
  elseif(line MATCHES "${_existential}")
    set(what "uses `any Protocol`")
  elseif(line MATCHES "${_counting}")
    set(what "counts references (${CMAKE_MATCH_1})")
  else()
    continue()
  endif()
  if(line MATCHES "loc \"([^\"]+)\":([0-9]+)")
    list(APPEND places "  ${CMAKE_MATCH_1}:${CMAKE_MATCH_2} ${what}")
  else()
    list(APPEND places "  ${function} ${what}")
  endif()
endforeach()
if(places)
  list(REMOVE_DUPLICATES places)
  list(JOIN places "\n" places)
  message(FATAL_ERROR "The kernel may not contain this code:\n${places}\n"
    "docs/design/01-types.md says why, and what to use. For a global, that is `Late`.")
endif()
if(STAMP)
  file(TOUCH "${STAMP}")
endif()
