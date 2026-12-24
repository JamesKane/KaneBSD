# SPDX-License-Identifier: BSD-2-Clause
#
# Refuses Swift that boxes an error. Run with cmake -P, and with SWIFTC, TRIPLE, FLAGS,
# INCLUDES, SOURCES and (optionally) STAMP.
#
# A throws(E) closure passed to a `rethrows` function is converted to an untyped one, which
# boxes E into `any Error`. Swift 6.4 compiles that conversion wrongly: at -Osize the caught
# error holds another value, and at -Onone the compiler crashes. Neither gives a diagnostic.
# The box is visible in the SIL the compiler writes before it optimises anything, so that is
# what is searched. An untyped `throw` boxes too, and the kernel may not use that either.
separate_arguments(flags UNIX_COMMAND "${FLAGS}")
set(includes)
foreach(dir IN LISTS INCLUDES)
  list(APPEND includes -I "${dir}")
endforeach()
execute_process(
  COMMAND "${SWIFTC}" -target ${TRIPLE} ${flags} ${includes} -wmo -emit-silgen
    -Xllvm -sil-print-debuginfo ${SOURCES} -o -
  OUTPUT_VARIABLE sil ERROR_VARIABLE errors RESULT_VARIABLE result)
if(NOT result EQUAL 0)
  message(FATAL_ERROR "The compiler failed before the check could run:\n${errors}")
endif()

# Lists split at ';' and join at '[', so both go before the text is cut into lines.
string(REGEX REPLACE "[][;]" " " sil "${sil}")
string(REGEX MATCHALL "alloc_existential_box[^\n]*" boxes "${sil}")
set(places)
foreach(box IN LISTS boxes)
  if(box MATCHES "loc \"([^\"]+)\":([0-9]+)")
    list(APPEND places "  ${CMAKE_MATCH_1}:${CMAKE_MATCH_2}")
  endif()
endforeach()
if(boxes AND NOT places)  # only in a thunk, which has no line of its own
  set(places "  (in code the compiler generated)")
endif()
if(places)
  list(REMOVE_DUPLICATES places)
  list(JOIN places "\n" places)
  message(FATAL_ERROR "This code boxes an error, which Swift 6.4 can compile wrongly:\n${places}\n"
    "Pass the closure to a function that is generic over its error, `throws(E)`, not to a "
    "`rethrows` one, and throw typed errors only. See docs/design/01-types.md, Errors.")
endif()
if(STAMP)
  file(TOUCH "${STAMP}")
endif()
