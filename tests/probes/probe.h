/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because what is being probed is how C arrives in Swift.
 */
#pragma once
#include <stdint.h>

void event(int);
_Bool ask(void);

struct fits { uint8_t bytes[4096]; };
struct too_large { uint8_t bytes[4097]; };

enum colour : uint32_t { COLOUR_RED = 1, COLOUR_BLUE = 7 };

/* Padding after `small` and after `last`. */
struct padded { uint8_t small; uint64_t large; uint8_t last; };

struct with_pointer { int number; void *pointer; };
struct __attribute__((swift_attr("safe"))) declared_safe;
struct declared_safe { int number; void *pointer; };

#define PLAIN_NUMBER 0x2000
#define CAST_NUMBER ((unsigned long)0x2000)

static inline uint32_t
mmio_read32(uintptr_t address)
{
	return *(volatile uint32_t *)address;
}

int32_t implemented_in_swift(int32_t);
