/* Load address 0x80010000; a function the port hooks or jumps to at each
   page's start or so, as funcs.tsv has them. */
ENTRY(main)
SECTIONS {
	. = 0x80010000;
	.main : { *(.text.main) *(.text*) }
	. = 0x80011000; .add : { *(.f_add) }
	. = 0x80011100; .tail : { *(.f_tail) }
	. = 0x80011200; .loop : { *(.f_loop) }
	. = 0x80012000; .switch : { *(.f_switch) }
	. = 0x80013000; .patched : { *(.f_patched) }
	. = 0x80013100; .bios : { *(.f_bios) }
	.data : { *(.rodata*) *(.data*) *(.bss*) *(COMMON) }
	/DISCARD/ : { *(.reginfo) *(.MIPS.abiflags) *(.pdr) *(.comment) *(.note*) *(.eh_frame*) *(.gnu*) }
}
