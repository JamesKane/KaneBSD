/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because what is being probed is where C headers are looked for. This machine has a
 * <time.h>, and the kernel must not see it.
 */
#pragma once
#include <time.h>
