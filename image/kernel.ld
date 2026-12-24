/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * The kernel's sections. The address is a placeholder: what loader.efi accepts on each
 * ISA is measured in M0's second step, and this file is written again from the result.
 */
ENTRY(_start)
SECTIONS
{
  . = 0xffffffff80200000;
  .text : { *(.text.entry) *(.text .text.*) }
  . = ALIGN(4096);
  .rodata : { *(.rodata .rodata.*) *(.data.rel.ro .data.rel.ro.*) *(.got .got.plt) }
  . = ALIGN(4096);
  .data : { *(.data .data.*) *(.sdata .sdata.*) }
  .bss : { *(.sbss .sbss.*) *(.bss .bss.*) *(COMMON) }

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
