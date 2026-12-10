// Differential test of muldiv_unit against a C model of RV32M. Checks the result of every op,
// the exact documented latency (MULLAT / DIVLAT, set by the Makefile), result == 0 whenever
// valid is low, junk on the inputs while busy, back-to-back starts and reset in mid-op.
// Usage: tb [N]   (N random ops after the fixed sets; default 2,000,000)
#include "Vmuldiv_unit.h"
#include "verilated.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <vector>
#include <random>
#ifndef MULLAT
#define MULLAT 2
#endif
#ifndef DIVLAT
#define DIVLAT 9
#endif

static Vmuldiv_unit* m;
static uint64_t ncycles = 0, nops = 0, nerr = 0;
static std::mt19937_64 rng(12345);

static uint32_t ref(int op, uint32_t a, uint32_t b) {
    int32_t sa = (int32_t)a, sb = (int32_t)b;
    switch (op) {
    case 0: return (uint32_t)((uint64_t)a * b);
    case 1: return (uint32_t)(((int64_t)sa * (int64_t)sb) >> 32);
    case 2: return (uint32_t)(((__int128)sa * (__int128)(uint64_t)b) >> 32);
    case 3: return (uint32_t)(((uint64_t)a * b) >> 32);
    case 4: if (b == 0) return 0xFFFFFFFFu; if (a == 0x80000000u && b == 0xFFFFFFFFu) return a; return (uint32_t)(sa / sb);
    case 5: if (b == 0) return 0xFFFFFFFFu; return a / b;
    case 6: if (b == 0) return a; if (a == 0x80000000u && b == 0xFFFFFFFFu) return 0; return (uint32_t)(sa % sb);
    case 7: if (b == 0) return a; return a % b;
    }
    return 0;
}

static void tick() {
    m->clk = 0; m->eval();
    m->clk = 1; m->eval();
    ncycles++;
}

static void fail(const char* what, int op, uint32_t a, uint32_t b, uint32_t got, uint32_t exp, int cyc) {
    if (nerr < 30)
        printf("FAIL %s op=%d a=%08x b=%08x got=%08x exp=%08x cyc=%d\n", what, op, a, b, got, exp, cyc);
    nerr++;
}

// Run one op. Starts in the cycle where we're called (requires !busy). garbage: drive random
// start/op/a/b while busy (must be ignored). Returns one cycle after the valid cycle, having
// checked that a start held during the valid cycle was ignored.
static void run_op(int op, uint32_t a, uint32_t b, bool garbage) {
    m->start = 1; m->op = op; m->a = a; m->b = b; m->reset = 0;
    m->clk = 0; m->eval();
    if (m->busy) { fail("busy_at_start", op, a, b, 0, 0, 0); }
    if (m->valid || m->result) fail("valid/result before start", op, a, b, m->result, 0, 0);
    tick();
    int lat = (op & 4) ? DIVLAT : MULLAT;
    for (int c = 1; c < 40; c++) {
        if (garbage) { m->start = rng() & 1; m->op = rng() & 7; m->a = rng(); m->b = (rng()&3)==0 ? 0 : (uint32_t)rng(); }
        else { m->start = 0; }
        m->clk = 0; m->eval();
        bool v = m->valid;
        if (c == lat - 1) {
            if (!v) fail("no valid at expected cycle", op, a, b, 0, 0, c);
            if (!m->busy) fail("valid without busy", op, a, b, 0, 0, c);
            uint32_t e = ref(op, a, b);
            if (m->result != e) fail("result", op, a, b, m->result, e, c);
            tick();   // the valid cycle ends; a start here must be ignored (busy=1)
            m->start = 0; m->clk = 0; m->eval();
            if (m->busy || m->valid || m->result) fail("busy/valid after done", op, a, b, m->result, 0, c);
            nops++;
            return;
        } else {
            if (v) fail("early valid", op, a, b, m->result, 0, c);
            if (m->result != 0) fail("result!=0 while !valid", op, a, b, m->result, 0, c);
            if (!m->busy) fail("busy dropped", op, a, b, 0, 0, c);
        }
        tick();
    }
}

static void do_reset() {
    m->reset = 1; m->start = 0; tick(); tick(); m->reset = 0;
}

static uint32_t rnd_logw() { // log-uniform width, random sign handling via op
    int w = rng() % 33;
    uint32_t v = w == 0 ? 0 : (uint32_t)(rng() & ((w == 32) ? 0xFFFFFFFFull : ((1ull << w) - 1)));
    if (w) v |= 1u << (w - 1);
    if ((rng() & 7) == 0) v = (uint32_t)-(int32_t)v;
    return v;
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    m = new Vmuldiv_unit;
    uint64_t nrand = argc > 1 ? strtoull(argv[1], 0, 0) : 2000000;
    m->clk = 0; m->reset = 1; m->start = 0; m->op = 0; m->a = 0; m->b = 0;
    tick(); tick(); m->reset = 0;

    uint64_t c0;
    // 1. exhaustive small: unsigned a in [0,4096) x b in [0,64): DIVU/REMU
    c0 = nops;
    for (uint32_t a = 0; a < 4096; a++)
        for (uint32_t b = 0; b < 64; b++) { run_op(5, a, b, false); run_op(7, a, b, true); }
    // signed a in [-2048,2048) x b in [-32,32): DIV/REM
    for (int32_t a = -2048; a < 2048; a++)
        for (int32_t b = -32; b < 32; b++) { run_op(4, a, b, true); run_op(6, a, b, false); }
    // MUL* small sweep
    for (int32_t a = -128; a < 128; a++)
        for (int32_t b = -128; b < 128; b++) for (int op = 0; op < 4; op++) run_op(op, a, b, (a ^ b) & 1);
    printf("exhaustive-small ops: %llu  errs=%llu\n", (unsigned long long)(nops - c0), (unsigned long long)nerr);

    // 2. edge set, all pairs, every op
    std::vector<uint32_t> E;
    for (int k = 0; k < 32; k++) {
        uint32_t p = 1u << k;
        for (uint32_t v : {p, p - 1, p + 1}) { E.push_back(v); E.push_back((uint32_t)-(int32_t)v); }
    }
    for (uint32_t v : {0x0u, 0xAAAAAAAAu, 0x55555555u, 0x0F0F0F0Fu, 0xF0F0F0F0u, 0x7FFFFFFFu, 0x80000000u,
                       0x80000001u, 0xFFFFFFFFu, 0xFFFFFFFEu, 0x7FFFFFFEu, 15u, 16u, 17u, 0x11111111u,
                       0xEEEEEEEEu, 0x12345678u, 0xDEADBEEFu, 0x10000000u, 0x0FFFFFFFu, 0x11111110u,
                       0x0AAAAAAAu, 0x15555555u, 0x0CCCCCCCu, 0x09249249u})
        E.push_back(v);
    c0 = nops;
    for (uint32_t a : E) for (uint32_t b : E) for (int op = 0; op < 8; op++) run_op(op, a, b, (rng() & 1));
    printf("edge pairs: %zu values, ops: %llu  errs=%llu\n", E.size(), (unsigned long long)(nops - c0), (unsigned long long)nerr);

    // 3. digit-targeted divides: a = q*d + r with every nibble pattern
    c0 = nops;
    for (int i = 0; i < 200000; i++) {
        uint32_t d = rnd_logw(); if (!d) d = 1;
        uint32_t q = (uint32_t)rng();
        int pat = rng() % 4;
        if (pat == 0) q = 0xFFFFFFFFu; else if (pat == 1) q = 0xFFFFFFFFu >> (rng() % 32);
        uint64_t a64 = (uint64_t)q * d + (rng() % d);
        uint32_t a = (a64 > 0xFFFFFFFFull) ? (uint32_t)(0xFFFFFFFFull - (rng() % d)) : (uint32_t)a64;
        run_op(5, a, d, false); run_op(7, a, d, false);
        run_op(4, a, d, true); run_op(6, a, d, true);
    }
    printf("digit-targeted ops: %llu  errs=%llu\n", (unsigned long long)(nops - c0), (unsigned long long)nerr);

    // 3b. first digit: the start cycle divides the top nibble of |a| by |b| < 16 from a table.
    // Every top nibble x low-bit patterns x every divisor in [-20, 20] and the nibble edges.
    c0 = nops;
    std::vector<uint32_t> D;
    for (int32_t d = -20; d <= 20; d++) D.push_back((uint32_t)d);
    for (uint32_t d : {0x10u, 0x1Fu, 0xFFFFFFF0u, 0xFFFFFFEFu, 0x8000000Fu, 0x80000000u, 0x7FFFFFFFu})
        D.push_back(d);
    for (uint32_t hi = 0; hi < 16; hi++)
        for (uint32_t lo : {0x0u, 0x1u, 0x7FFFFFFu, 0xFFFFFFFu, 0x8000000u, 0x5A5A5A5u})
            for (uint32_t d : D)
                for (int op = 4; op < 8; op++) run_op(op, (hi << 28) | lo, d, (rng() & 1));
    printf("first-digit ops: %llu  errs=%llu\n", (unsigned long long)(nops - c0), (unsigned long long)nerr);

    // 4. random ops (uniform + log-width), with resets mid-op
    c0 = nops; uint64_t nresets = 0;
    for (uint64_t i = 0; i < nrand; i++) {
        int op = rng() & 7;
        uint32_t a = (rng() & 1) ? (uint32_t)rng() : rnd_logw();
        uint32_t b = (rng() & 1) ? (uint32_t)rng() : rnd_logw();
        if ((rng() % 64) == 0) {
            // reset mid-op: start an op with junk, abort after k cycles (or same cycle), then verify
            m->start = 1; m->op = rng() & 7; m->a = rng(); m->b = rng();
            int k = rng() % 12;
            if (k == 0) { m->reset = 1; tick(); m->reset = 0; }   // reset + start same cycle: reset wins
            else { tick(); m->start = rng() & 1; for (int j = 1; j < k; j++) tick(); m->reset = 1; tick(); m->reset = 0; }
            m->start = 0; m->clk = 0; m->eval();
            if (m->busy || m->valid || m->result) fail("not idle after reset", op, a, b, m->result, 0, k);
            nresets++;
        }
        run_op(op, a, b, (rng() & 3) == 0);   // immediately back-to-back with the previous op
    }
    printf("random ops: %llu (resets mid-op: %llu)  errs=%llu\n", (unsigned long long)(nops - c0),
           (unsigned long long)nresets, (unsigned long long)nerr);
    printf("TOTAL ops=%llu cycles=%llu errs=%llu\n", (unsigned long long)nops, (unsigned long long)ncycles,
           (unsigned long long)nerr);
    delete m;
    return nerr ? 1 : 0;
}
