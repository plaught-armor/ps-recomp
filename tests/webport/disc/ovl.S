# The two overlays, each at 0x80100000 (ovl.ld): an id word, then at 0x10 a
# function the program calls in both. The port hooks A's.
	.set noreorder
	.text
	.word ID
	.word 0, 0, 0
twice:
	addiu $v0, $zero, 0
	addiu $t0, $zero, ID
1:	addu $v0, $v0, $a0
	addiu $t0, $t0, -1
	bne $t0, $zero, 1b
	nop
	jr $ra
	nop
	.balign 16
