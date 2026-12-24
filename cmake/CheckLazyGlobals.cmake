# SPDX-License-Identifier: BSD-2-Clause
#
# Refuses Swift that makes a global at its first use. Run with cmake -P, and with the
# variables of CheckBoxedErrors.cmake.
#
# Such a use goes through swift_once. An interrupt that arrives in the middle of the first
# one, and needs the same global, waits for ever. Whether a global is lazy is known only
# after optimising, and the call is then often inlined, so that the object has no trace of
# it. In the optimised SIL it is still one instruction.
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

# Lists split at ';' and join at '[', so both go before the text is cut into lines.
string(REGEX REPLACE "[][;]" " " sil "${sil}")
string(REGEX MATCHALL "\nsil [^\n]*|builtin \"once\"[^\n]*" lines "${sil}")
set(places)
set(function "")
foreach(line IN LISTS lines)
  if(line MATCHES "^\nsil ")
    string(REGEX MATCH "@[^ ]+" function "${line}")
  elseif(function MATCHES "^@\\$es")
    # The standard library's, copied into every module that has an enum with raw values:
    # the seed of Hasher. Nothing in the kernel hashes with it.
  elseif(line MATCHES "loc \"([^\"]+)\":([0-9]+)")
    list(APPEND places "  ${CMAKE_MATCH_1}:${CMAKE_MATCH_2}")
  else()
    list(APPEND places "  in ${function}")
  endif()
endforeach()
if(places)
  list(REMOVE_DUPLICATES places)
  list(JOIN places "\n" places)
  message(FATAL_ERROR "This code uses a global that is made at its first use:\n${places}\n"
    "Make it a constant, or start it during the boot with `Late` (foundation/Late.swift).")
endif()
if(STAMP)
  file(TOUCH "${STAMP}")
endif()
