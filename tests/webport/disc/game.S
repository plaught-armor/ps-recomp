# The test's PS1 program (tests/webport): the functions the port
# hooks and those that call them, at fixed addresses (game.ld). Its results
# go to STATUS, where the port checks them each vblank.
	.set noreorder
	.set noat
	.text

	.section .f_add,"ax"
	.globl add
add:	# a0 + a1. Hooked.
	addu $v0, $a0, $a1
	jr $ra
	nop

	.section .f_tail,"ax"
	.globl tail
tail:	# add(a0 * 2, a1) by a jump: the hook takes it.
	sll $a0, $a0, 1
	j add
	nop

	.section .f_loop,"ax"
	.globl loop
loop:	# a0 * 3 + a1, a loop back to its own first word. Hooked: once a call.
	addiu $a1, $a1, 3
	addiu $a0, $a0, -1
	bne $a0, $zero, loop
	nop
	move $v0, $a1
	jr $ra
	nop

	.section .f_switch,"ax"
	.globl change
change:	# a0 + what the second thread left. Hooked: the thread switch is made
	# inside the hook's call of the original.
	addiu $sp, $sp, -24
	sw $ra, 16($sp)
	sw $a0, 20($sp)
	lui $t0, 0x8002
	lw $a0, 0x44($t0)
	li $t2, 0xb0
	jalr $t2
	li $t1, 0x10
	lui $t0, 0x8002
	lw $v0, 0x48($t0)
	lw $a0, 20($sp)
	nop
	addu $v0, $v0, $a0
	lw $ra, 16($sp)
	nop
	jr $ra
	addiu $sp, $sp, 24

	.globl thread
thread:	# The second thread: counts in STATUS + 0x48, then back to the first.
	lui $s0, 0x8002
1:	lw $v0, 0x48($s0)
	nop
	addiu $v0, $v0, 1
	sw $v0, 0x48($s0)
	lui $a0, 0xff00
	li $t2, 0xb0
	jalr $t2
	li $t1, 0x10
	b 1b
	nop

	.section .f_patched,"ax"
	.globl patched
patched: # a0 + 100, or a0 with the patch (port/patches.tsv) at the addition.
	move $v0, $a0
	bltz $zero, 2f
	nop
	addiu $v0, $v0, 100
	nop
2:	jr $ra
	nop

	.section .f_bios,"ax"
	.globl open_thread
open_thread:
	li $t2, 0xb0
	jr $t2
	li $t1, 0x0e

	.data
	.globl ovl_a
	.globl ovl_b
	.balign 4
ovl_a:	.incbin "ovl_a.bin"
	.balign 4
ovl_b:	.incbin "ovl_b.bin"
