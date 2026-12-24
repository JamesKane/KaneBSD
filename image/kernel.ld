/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * The kernel's sections, in the form that FreeBSD's loader.efi accepts:
 * docs/design/02-arch-boot.md, "What the loader accepts".
 */
ENTRY(_start)
PHDRS
{
  /* The ELF headers are part of the first segment: the loader reads them from its page. */
  rodata PT_LOAD FILEHDR PHDRS FLAGS(4);
  text PT_LOAD FLAGS(5);
  data PT_LOAD FLAGS(6);
  dynamic PT_DYNAMIC FLAGS(6);
}
SECTIONS
{
  . = kernel_base + SIZEOF_HEADERS;
  .hash : { *(.hash) } :rodata
  .dynsym : { *(.dynsym) }
  .dynstr : { *(.dynstr) }
  .rodata : { *(.rodata .rodata.*) }
  .fixups : { fixups_start = .; KEEP(*(.fixups)) fixups_end = .; }
  /* The build ID, which the crash dump carries. */
  .note.gnu.build-id : { kane_build_id = .; KEEP(*(.note.gnu.build-id)) }

  . = ALIGN(4096);
  kernel_text_start = .;
  .text : { *(.text .text.*) } :text

  . = ALIGN(4096);
  kernel_data_start = .;
  .dynamic : { *(.dynamic) } :data :dynamic
  .data : { *(.data.rel.ro .data.rel.ro.*) *(.got .got.plt) *(.data .data.*) *(.sdata .sdata.*) } :data
  .bss : { *(.sbss .sbss.*) *(.bss .bss.*) *(COMMON) }
  . = ALIGN(4096);
  kernel_image_end = .;

  /* Metadata that nothing in the image reads. */
  /DISCARD/ : { *(.swift_modhash) *(.swift1_autolink_entries) *(.eh_frame) *(.note.GNU-stack) }

  .comment 0 : { *(.comment) }
  .llvm_addrsig 0 : { *(.llvm_addrsig) }
  .riscv.attributes 0 : { *(.riscv.attributes) }
  .debug_abbrev 0 : { *(.debug_abbrev) }
  .debug_addr 0 : { *(.debug_addr) }
  .debug_aranges 0 : { *(.debug_aranges) }
  .debug_info 0 : { *(.debug_info) }
  .debug_line 0 : { *(.debug_line) }
  .debug_line_str 0 : { *(.debug_line_str) }
  .debug_loc 0 : { *(.debug_loc) }
  .debug_loclists 0 : { *(.debug_loclists) }
  .debug_names 0 : { *(.debug_names) }
  .debug_ranges 0 : { *(.debug_ranges) }
  .debug_rnglists 0 : { *(.debug_rnglists) }
  .debug_str 0 : { *(.debug_str) }
  .debug_str_offsets 0 : { *(.debug_str_offsets) }
  .debug_frame 0 : { *(.debug_frame) }
  .symtab 0 : { *(.symtab) }
  .shstrtab 0 : { *(.shstrtab) }
  .strtab 0 : { *(.strtab) }
}
