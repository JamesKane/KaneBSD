/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because each of these is an instruction or a volatile access that Swift
 * cannot write. The addresses are those of QEMU's machines.
 */
#pragma once
#include <stdint.h>

static inline void
early_console_putc(uint8_t byte)
{
#if defined(__x86_64__)
	/* COM1. Bit 5 of the line status is "transmitter empty". */
	uint8_t status;

	do {
		__asm__ volatile("inb %1, %0" : "=a"(status) : "Nd"((uint16_t)0x3fd));
	} while ((status & 0x20) == 0);
	__asm__ volatile("outb %0, %1" : : "a"(byte), "Nd"((uint16_t)0x3f8));
#elif defined(__aarch64__)
	/* The PL011 of `virt`. Bit 5 of the flag register is "transmit FIFO full". */
	volatile uint32_t *uart = (volatile uint32_t *)0x09000000;

	while ((uart[0x18 / 4] & 0x20) != 0)
		;
	uart[0] = byte;
#elif defined(__riscv)
	/* SBI's debug console, "write byte". It needs no address. */
	register unsigned long a0 __asm__("a0") = byte;
	register unsigned long a1 __asm__("a1");
	register unsigned long a6 __asm__("a6") = 2;
	register unsigned long a7 __asm__("a7") = 0x4442434e;

	__asm__ volatile("ecall" : "+r"(a0), "=r"(a1) : "r"(a6), "r"(a7) : "memory");
#endif
}
