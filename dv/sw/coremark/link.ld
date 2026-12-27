OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY {
   ram (rwx) : ORIGIN = 0x200, LENGTH = 256K - 0x200
}

SECTIONS {
   .text : { KEEP(*(.text.init)) *(.text .text.*) } > ram
   .rodata : { *(.rodata .rodata.* .srodata .srodata.*) } > ram
   .data : { *(.data .data.* .sdata .sdata.*) } > ram
   .bss (NOLOAD) : {
      . = ALIGN(4);
      __bss_start = .;
      *(.bss .bss.* .sbss .sbss.* COMMON)
      . = ALIGN(4);
      __bss_end = .;
   } > ram
   __stack_top = ORIGIN(ram) + LENGTH(ram);
   ASSERT(__bss_end <= __stack_top - 16384, "CoreMark image leaves less than 16 KiB for stack")
}
