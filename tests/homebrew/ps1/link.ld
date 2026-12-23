/* A PS-X EXE: its 0x800-byte header, then the program at 0x80010000. */
OUTPUT_FORMAT("elf32-tradlittlemips")
ENTRY(_start)
SECTIONS
{
	.header 0x8000f800 : {
		BYTE(0x50) BYTE(0x53) BYTE(0x2d) BYTE(0x58) BYTE(0x20) BYTE(0x45) BYTE(0x58) BYTE(0x45)
		. = 0x10;
		LONG(ABSOLUTE(_start)) LONG(0)
		LONG(0x80010000) LONG(__end - 0x80010000)
		. = 0x30;
		LONG(0x801fff00) LONG(0)
		. = 0x800;
	}
	.text 0x80010000 : { *(.text.start) *(.text .text.*) }
	.rodata : { *(.rodata .rodata.*) }
	.data : { *(.data .data.*) }
	_gp = ALIGN(16) + 0x7ff0;
	.sdata : { *(.sdata .sdata.*) . = ALIGN(2048); }
	__end = .;
	__bss_start = .;
	.sbss (NOLOAD) : { *(.sbss .sbss.*) *(.scommon) }
	.bss (NOLOAD) : { *(.bss .bss.*) *(COMMON) . = ALIGN(4); }
	__bss_end = .;
	/DISCARD/ : { *(.reginfo) *(.MIPS.abiflags) *(.pdr) *(.comment) *(.note*) *(.gnu.attributes) *(.mdebug*) *(.eh_frame) }
}
