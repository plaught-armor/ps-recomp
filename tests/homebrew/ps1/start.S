/* Entry, the assets, the BIOS calls and the interrupt's register save. */
	.set noreorder
	.section .text.start
	.globl _start
_start:
	la    $t0, __bss_start
	la    $t1, __bss_end
1:	sw    $zero, 0($t0)
	addiu $t0, $t0, 4
	sltu  $t2, $t0, $t1
	bnez  $t2, 1b
	nop
	la    $gp, _gp
	j     main
	nop

	.section .text
	.macro bios name, vector, fn
	.globl \name
	.type \name, @function
\name:
	li    $t2, \vector
	jr    $t2
	li    $t1, \fn
	.endm
	bios OpenEvent, 0xb0, 0x08
	bios EnableEvent, 0xb0, 0x0c
	bios StartRCnt, 0xb0, 0x04
	bios ChangeClearPAD, 0xb0, 0x5b
	bios ChangeClearRCnt, 0xc0, 0x0a
	bios FlushCache, 0xa0, 0x44

	.globl EnterCriticalSection
EnterCriticalSection:
	li    $a0, 1
	syscall
	jr    $ra
	nop
	.globl ExitCriticalSection
ExitCriticalSection:
	li    $a0, 2
	syscall
	jr    $ra
	nop

	.section .rodata
	.balign 4
	.globl assets
assets:
	.incbin "ASSETS.BIN"
