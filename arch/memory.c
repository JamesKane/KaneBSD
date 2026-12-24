/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because the compiler calls these by name from any code, and would turn a Swift loop
 * that does the same work into a call to itself. Plain on purpose: M1 measures, and takes
 * FreeBSD's tuned ones where they matter.
 */
#include <stddef.h>

void *memset(void *, int, size_t);
void *memcpy(void *restrict, const void *restrict, size_t);
void *memmove(void *, const void *, size_t);
int memcmp(const void *, const void *, size_t);

void *
memset(void *to, int value, size_t count)
{
	unsigned char *bytes = to;

	while (count-- > 0)
		*bytes++ = (unsigned char)value;
	return (to);
}

void *
memcpy(void *restrict to, const void *restrict from, size_t count)
{
	unsigned char *target = to;
	const unsigned char *source = from;

	while (count-- > 0)
		*target++ = *source++;
	return (to);
}

void *
memmove(void *to, const void *from, size_t count)
{
	unsigned char *target = to;
	const unsigned char *source = from;

	if ((size_t)(target - source) >= count)
		return (memcpy(to, from, count));
	while (count-- > 0)
		target[count] = source[count];
	return (to);
}

int
memcmp(const void *left, const void *right, size_t count)
{
	const unsigned char *a = left, *b = right;

	for (; count > 0; a++, b++, count--)
		if (*a != *b)
			return (*a - *b);
	return (0);
}
