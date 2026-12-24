# SPDX-License-Identifier: BSD-2-Clause
# Every check of one Swift module's code, for kane_swift_module.
set(_stamp "${STAMP}")
set(STAMP "")  # written when all of them have passed
include("${CMAKE_CURRENT_LIST_DIR}/CheckForbiddenCode.cmake")
include("${CMAKE_CURRENT_LIST_DIR}/CheckBoxedErrors.cmake")
file(TOUCH "${_stamp}")
