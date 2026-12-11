// rvc_expand over every 16-bit input: prints "hhhh xxxxxxxx i" (input, expansion, illegal)
// per line for the quadrants 0-2 (low bits != 11), and checks that a few 32-bit words pass
// through unchanged. rvc_check.py compares the lines against objdump.
#include "Vrvc_expand.h"
#include "verilated.h"
#include <cstdio>

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    Vrvc_expand *m = new Vrvc_expand;
    for (unsigned h = 0; h < 0x10000; h++) {
        if ((h & 3) == 3) continue;
        m->raw = 0xABCD0000u | h;   // the upper half must not matter
        m->eval();
        printf("%04x %08x %d\n", h, (unsigned)m->x, (int)m->illegal);
    }
    const unsigned w32[] = {0x00000013u, 0xFFFFFFFFu, 0x12345677u, 0x0000706Fu, 0xC0002573u};
    for (unsigned w : w32) {
        m->raw = w;
        m->eval();
        if (m->x != w || m->illegal) {
            fprintf(stderr, "MISMATCH 32-bit %08x passed as %08x illegal=%d\n", w, (unsigned)m->x,
                    (int)m->illegal);
            return 1;
        }
    }
    delete m;
    return 0;
}
