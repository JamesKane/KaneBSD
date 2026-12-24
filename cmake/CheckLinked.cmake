# SPDX-License-Identifier: BSD-2-Clause
#
# Refuses a linked kernel that contains Swift's runtime. Run with cmake -P, and with NM and
# KERNEL. Every object carries the runtime, and the linker drops what nothing uses. So what
# is left here is used, also when the use is inside the standard library.
execute_process(COMMAND "${NM}" --just-symbol-name "${KERNEL}" OUTPUT_VARIABLE symbols RESULT_VARIABLE result)
if(NOT result EQUAL 0 OR NOT symbols MATCHES "(^|\n)kernel_main\n")
  message(FATAL_ERROR "Cannot read the symbols of ${KERNEL}")
endif()
string(REGEX MATCHALL "(^|\n)_?swift_[A-Za-z0-9_]*" found "${symbols}")
list(TRANSFORM found STRIP)
# Data that is kept in every image. Neither is a function.
list(REMOVE_ITEM found _swift_embedded_error_metadata_storage _swift_exceptionPersonality)
if(found)
  list(JOIN found "\n  " found)
  message(FATAL_ERROR "The kernel contains Swift's runtime:\n  ${found}\n"
    "`ld.lld --why-live=<name>` says what uses it.")
endif()
