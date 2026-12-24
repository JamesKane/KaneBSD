/*
 * SPDX-License-Identifier: BSD-2-Clause
 * Written by `./kb abi` from FreeBSD's sources. Do not edit.
 *
 * C, because the compiler must check these before any Swift is built. The numbers
 * were computed for FreeBSD's own target, and are checked here for ours.
 */
#include "CLoader/abi.h"

#define RECORD(type, size, alignment) \
	static_assert(sizeof(type) == size && alignof(type) == alignment, #type)
#define FIELD(type, field, offset) \
	static_assert(__builtin_offsetof(type, field) == offset, #type "." #field)

RECORD(struct efi_fb, 48, 8);
FIELD(struct efi_fb, fb_addr, 0);
FIELD(struct efi_fb, fb_size, 8);
FIELD(struct efi_fb, fb_height, 16);
FIELD(struct efi_fb, fb_width, 20);
FIELD(struct efi_fb, fb_stride, 24);
FIELD(struct efi_fb, fb_mask_red, 28);
FIELD(struct efi_fb, fb_mask_green, 32);
FIELD(struct efi_fb, fb_mask_blue, 36);
FIELD(struct efi_fb, fb_mask_reserved, 40);
RECORD(struct efi_map_header, 24, 8);
FIELD(struct efi_map_header, memory_size, 0);
FIELD(struct efi_map_header, descriptor_size, 8);
FIELD(struct efi_map_header, descriptor_version, 16);

#ifdef __x86_64__
RECORD(struct vbe_fb, 48, 8);
FIELD(struct vbe_fb, fb_addr, 0);
FIELD(struct vbe_fb, fb_size, 8);
FIELD(struct vbe_fb, fb_height, 16);
FIELD(struct vbe_fb, fb_width, 20);
FIELD(struct vbe_fb, fb_stride, 24);
FIELD(struct vbe_fb, fb_mask_red, 28);
FIELD(struct vbe_fb, fb_mask_green, 32);
FIELD(struct vbe_fb, fb_mask_blue, 36);
FIELD(struct vbe_fb, fb_mask_reserved, 40);
FIELD(struct vbe_fb, fb_bpp, 44);
RECORD(struct xen_header, 16, 8);
FIELD(struct xen_header, flags, 0);
FIELD(struct xen_header, modulep_offset, 8);
#endif
