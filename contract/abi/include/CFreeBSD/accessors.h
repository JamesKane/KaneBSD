/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because Swift does not import these fields: arrays with no length, and arrays of
 * 128-bit integers. One function for each, added when something needs it.
 */
#pragma once

static inline struct vdso_timehands * _Nonnull
abi_timehands(struct vdso_timekeep * _Nonnull timekeep)
{
	return (timekeep->tk_th);
}

#ifdef __aarch64__
/* 32 registers of 16 bytes. */
static inline void * _Nonnull
abi_vector_registers(struct fpregs * _Nonnull registers)
{
	return (registers->fp_q);
}
#endif
