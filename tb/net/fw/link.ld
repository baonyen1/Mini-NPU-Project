/* .text only, entry at address 0 (the reset PC). A data section would land after it and build.sh rejects it. */
ENTRY(_start)
SECTIONS
{
    . = 0x00000000;
    .text : { *(.text.init) *(.text .text.*) }
}
