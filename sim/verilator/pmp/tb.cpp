// pmp_unit vs a C model of the PMP decision (first match wins, SPRR remap ANDed with the raw
// code, then the matched entry's APRR slot, the L/M-mode rule, the U no-match rule; an AMO's
// write also needs R; the second fetch check, FETCH_HI, at pc_hi). NPV = the physical entry
// count the RTL was built with (4, 8 or 16).
#include "Vpmp_unit.h"
#include "verilated.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>

static std::mt19937_64 rng(12345);
static uint32_t r32() { return (uint32_t)rng(); }

int main(int argc, char **argv) {
    long n = argc > 1 ? atol(argv[1]) : 300000;
    Verilated::commandArgs(argc, argv);
    Vpmp_unit *m = new Vpmp_unit;
    const uint32_t addrs[6] = {0x8000A000, 0x8000A004, 0x8000B000, 0x8000BFFC, 0x8000C000, 0x10};
    long errs = 0;
    for (long it = 0; it < n; it++) {
        uint8_t cfg[16] = {0};
        uint32_t pa[16] = {0};
        uint64_t aprr = 0;
        for (int j = 0; j < NPV; j++) {
            cfg[j] = (rng() % 3 == 0) ? 0 : (uint8_t)(r32() & 0x9F);
            switch (rng() % 4) {
            case 0: pa[j] = (addrs[rng() % 6] >> 2) | 0x1FF; break;    // NAPOT 4 KiB
            case 1: pa[j] = addrs[rng() % 6] >> 2; break;
            case 2: pa[j] = (addrs[rng() % 6] >> 2) + (rng() % 2048); break;
            default: pa[j] = r32();
            }
            aprr |= (rng() % 2) ? 7ull << (3 * j) : (uint64_t)(r32() & 7) << (3 * j);
        }
        uint32_t lut = r32() & 0xFFFFFF;
        int sen = rng() % 2, pm = (rng() % 2) ? 3 : 0, dp = (rng() % 2) ? 3 : 0;
        uint32_t pc = addrs[rng() % 6] + ((rng() % 4) ? 0 : (r32() & 0xFFC));
        uint32_t da = addrs[rng() % 6] + ((rng() % 4) ? 0 : (r32() & 0xFFC));
        // A straddling instruction's high half is in the next word; sometimes anywhere.
        uint32_t ph = (rng() % 4) ? pc + 4 : addrs[rng() % 6] + (r32() & 0xFFC);
        // One direction at a time, as the core drives it (an AMO will need both: phase 3.1).
        int op = rng() % 3, rd = op == 1, wr = op == 2;
        int rmw = wr && (rng() % 2);   // an AMO: a write that also needs R

#if NPV == 4
        uint32_t c = 0;
        for (int j = 0; j < 4; j++) c |= (uint32_t)cfg[j] << (8 * j);
        m->pmpcfg = c;
#elif NPV == 8
        uint64_t c = 0;
        for (int j = 0; j < 8; j++) c |= (uint64_t)cfg[j] << (8 * j);
        m->pmpcfg = c;
#else
        for (int w = 0; w < 4; w++) {
            uint32_t c = 0;
            for (int b = 0; b < 4; b++) c |= (uint32_t)cfg[4 * w + b] << (8 * b);
            m->pmpcfg[w] = c;
        }
#endif
        for (int j = 0; j < NPV; j++) m->pmpaddr_bus[j] = pa[j];
        m->aprr_mask = aprr;
        m->sprr_lut = lut; m->sprr_en = sen; m->priv_mode = pm; m->data_priv = dp;
        m->pc = pc; m->pc_hi = ph; m->data_addr = da; m->data_read = rd; m->data_write = wr;
        m->data_rmw = rmw;
        m->eval();

        auto match = [&](int j, uint32_t a) -> bool {
            int A = (cfg[j] >> 3) & 3;
            uint32_t x = (a >> 2) & 0x3FFFFFFF, p = pa[j] & 0x3FFFFFFF;
            if (A == 1) { uint32_t lo = j ? (pa[j - 1] & 0x3FFFFFFF) : 0; return x >= lo && x < p; }
            if (A == 2) return x == p;
            if (A == 3) { uint32_t mk = ~(p ^ ((p + 1) & 0x3FFFFFFF)) & 0x3FFFFFFF; return ((x ^ p) & mk) == 0; }
            return false;
        };
        bool any = false;
        for (int j = 0; j < NPV; j++) if ((cfg[j] >> 3) & 3) any = true;
        auto eff = [&](int j, bool overlays) -> int {
            int code = cfg[j] & 7;
            if (!overlays) return code;
            int rm = sen ? (((lut >> (3 * code)) & 7) & code) : code;
            return rm & (int)((aprr >> (3 * j)) & 7);
        };
        auto ifault = [&](uint32_t a) -> int {
            int fi = -1;
            for (int j = 0; j < NPV && fi < 0; j++) if (match(j, a)) fi = j;
            if (fi < 0) return (pm == 0) && any;
            int e = eff(fi, true);
            return (pm == 3) ? ((cfg[fi] >> 7) && !(e & 4)) : !(e & 4);
        };
        int fd = -1, fi = -1;
        for (int j = 0; j < NPV; j++) {
            if (fi < 0 && match(j, pc)) fi = j;
            if (fd < 0 && match(j, da)) fd = j;
        }
        int ei = ifault(pc), eh = ifault(ph), el[2], es[2];   // [0] raw PMP, [1] with the overlays
        for (int ov = 0; ov < 2; ov++) {
            if (fd >= 0) {
                int e = eff(fd, ov);
                bool bind = (dp == 3) ? (cfg[fd] >> 7) : true;
                el[ov] = rd && bind && !(e & 1);
                es[ov] = wr && bind && (!(e & 2) || (rmw && !(e & 1)));
            } else {
                el[ov] = rd && dp == 0 && any;
                es[ov] = wr && dp == 0 && any;
            }
        }
        int lo = el[1] && !el[0], so = es[1] && !es[0];
        if (m->pmp_instr_fault != ei || m->pmp_instr_fault_hi != eh || m->pmp_load_fault != el[1] || m->pmp_store_fault != es[1] ||
            m->pmp_data_fault != (el[1] | es[1]) || m->load_overlay != lo || m->store_overlay != so ||
            m->perm_overlay != (lo | so)) {
            if (errs < 5)
                printf("MISMATCH it=%ld fi=%d fd=%d got i%d h%d l%d s%d lo%d so%d exp i%d h%d l%d s%d lo%d so%d\n",
                       it, fi, fd, m->pmp_instr_fault, m->pmp_instr_fault_hi, m->pmp_load_fault,
                       m->pmp_store_fault, m->load_overlay, m->store_overlay, ei, eh, el[1], es[1], lo, so);
            errs++;
        }
    }
    printf("pmp_unit NP=%d: %ld random vectors, %ld mismatches\n", NPV, n, errs);
    delete m;
    return errs != 0;
}
