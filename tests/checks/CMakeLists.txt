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
_check_test(LazyGlobals lazy-globals.refuses-first-use LazyGlobal.swift)
set_tests_properties(lazy-globals.refuses-first-use PROPERTIES
  PASS_REGULAR_EXPRESSION "LazyGlobal\\.swift:8\n")
_check_test(LazyGlobals lazy-globals.accepts-constants StaticGlobals.swift)
