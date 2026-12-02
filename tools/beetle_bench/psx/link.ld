/* Stand-in PlayStation BIOS image (RewindBox bench, never a console's BIOS): a boot stub at the
   reset vector copies the program to RAM and runs it there, as a game would run. */
OUTPUT_ARCH(mips)
ENTRY(_boot)
MEMORY {
  ROM (rx)  : ORIGIN = 0xBFC00000, LENGTH = 512K
  RAM (rwx) : ORIGIN = 0x80010000, LENGTH = 1856K
}
SECTIONS {
  .boot : { KEEP(*(.boot)) } > ROM
  .text : ALIGN(16) {
    _text_start = .;
    *(.text.start) *(.text*) *(.rodata*) *(.data*) *(.sdata*)
    . = ALIGN(4);
    _text_end = .;
  } > RAM AT > ROM
  _text_load = LOADADDR(.text);
  .bss (NOLOAD) : ALIGN(16) { _bss_start = .; *(.bss*) *(.sbss*) *(COMMON) . = ALIGN(4); _bss_end = .; } > RAM
  /DISCARD/ : { *(.MIPS.abiflags) *(.reginfo) *(.pdr) *(.comment) *(.gnu.attributes) *(.mdebug*) *(.note*) }
}
