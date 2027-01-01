/* Smallest C program: a string constant is read from the DTCM and printed on SIM_PUTC. */
#include "sim.h"

int main(void)
{
    sim_puts("OK\n");
    return 0;
}
