# Reset vector of the stand-in BIOS: memory/cache setup as the console's own BIOS does, then the
# program is copied from ROM to RAM (0x80010000), .bss cleared, and main() runs from RAM.
        .set noreorder
        .section .boot,"ax"
        .globl _boot
_boot:
        lui     $t0, 0x1F80
        li      $t1, 0x00000B88          # RAM size register (2 MiB, as the BIOS sets it)
        sw      $t1, 0x1060($t0)
        lui     $t0, 0xFFFE
        li      $t1, 0x0001E988          # cache control: instruction cache on, as the BIOS sets it
        sw      $t1, 0x0130($t0)
        lui     $sp, 0x801F
        ori     $sp, $sp, 0xFF00
        la      $t0, _text_load
        la      $t1, _text_start
        la      $t2, _text_end
1:      lw      $t3, 0($t0)
        addiu   $t0, $t0, 4
        sw      $t3, 0($t1)
        addiu   $t1, $t1, 4
        bne     $t1, $t2, 1b
        nop
        la      $t1, _bss_start
        la      $t2, _bss_end
2:      beq     $t1, $t2, 3f
        nop
        sw      $zero, 0($t1)
        b       2b
        addiu   $t1, $t1, 4
3:      la      $t0, main
        jr      $t0
        nop
