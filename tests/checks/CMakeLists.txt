# SPDX-License-Identifier: BSD-2-Clause
# Each build check is run on code it must refuse and on code it must accept. A check
# that never fails looks the same as one that works.
function(_check_test check name file)
  add_test(NAME ${name} COMMAND ${CMAKE_COMMAND} "-DSWIFTC=${CMAKE_Swift_COMPILER}"
    "-DTRIPLE=${KANE_SWIFT_TRIPLE}" "-DFLAGS=${CMAKE_Swift_FLAGS}"
    "-DSOURCES=${CMAKE_CURRENT_SOURCE_DIR}/${file}"
    -P "${PROJECT_SOURCE_DIR}/cmake/Check${check}.cmake")
endfunction()
_check_test(BoxedErrors boxed-errors.refuses-rethrows BoxedByRethrows.swift)
set_tests_properties(boxed-errors.refuses-rethrows PROPERTIES
  PASS_REGULAR_EXPRESSION "BoxedByRethrows\\.swift:7\n")
_check_test(BoxedErrors boxed-errors.refuses-untyped-throw BoxedByUntypedThrow.swift)
set_tests_properties(boxed-errors.refuses-untyped-throw PROPERTIES
  PASS_REGULAR_EXPRESSION "BoxedByUntypedThrow\\.swift:5\n")
_check_test(BoxedErrors boxed-errors.accepts-typed TypedErrors.swift)
foreach(_case
    "LazyGlobal|LazyGlobal\\.swift:8 uses a global that is made at its first use"
    "Class|useyS2iFTo counts references .alloc_ref"
    "CapturingClosure|CapturingClosure\\.swift:3 counts references"
    "ArrayLiteral|sumySiSaySiGF uses Array"
    "Text|lenySiSSF uses String"
    "Existential|Existential\\.swift:5 uses `any Protocol`"
    "FloatingPoint|FloatingPoint\\.swift:2 uses floating point")
  string(REPLACE "|" ";" _case "${_case}")
  list(GET _case 0 _file)
  list(GET _case 1 _text)
  _check_test(ForbiddenCode forbidden-code.refuses-${_file} ${_file}.swift)
  set_tests_properties(forbidden-code.refuses-${_file} PROPERTIES PASS_REGULAR_EXPRESSION "${_text}")
endforeach()
_check_test(ForbiddenCode forbidden-code.accepts-constants StaticGlobals.swift)

# A kernel that keeps one function of the runtime.
file(CONFIGURE OUTPUT runtime.S CONTENT ".globl kernel_main, swift_retain\nkernel_main:\nswift_retain:\n")
add_library(check-runtime OBJECT "${CMAKE_CURRENT_BINARY_DIR}/runtime.S")
add_test(NAME linked.refuses-the-runtime COMMAND ${CMAKE_COMMAND} "-DNM=${KANE_TOOLCHAIN}/usr/bin/llvm-nm"
  "-DKERNEL=$<TARGET_OBJECTS:check-runtime>" -P "${PROJECT_SOURCE_DIR}/cmake/CheckLinked.cmake")
set_tests_properties(linked.refuses-the-runtime PROPERTIES PASS_REGULAR_EXPRESSION "runtime:[ \n]+swift_retain")
