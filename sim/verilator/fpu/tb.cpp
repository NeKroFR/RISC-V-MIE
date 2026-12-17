// Differential test of fpu_unit against the host's IEEE single precision (SSE/FMA hardware under
// fesetround/fetestexcept, which like RISC-V detects tininess after rounding). What the host
// doesn't have is modelled here: RMM (ties away: the host's nearest result, corrected when the
// exact value is a tie), canonical NaNs, the NV rules for NaN operands, min/max, compares,
// class and the saturating conversions. Results, flags and the documented latency of every op,
// in all five rounding modes. Usage: tb [N]  (N random vectors per op and mode)
#include "Vfpu_unit.h"
#include "verilated.h"
#include <cfenv>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <vector>
#pragma STDC FENV_ACCESS ON

enum { ADD, SUB, MUL, MADD, MSUB, NMSUB, NMADD, DIV, SQRT, SGNJ, SGNJN, SGNJX, MIN, MAX, EQ, LT, LE,
       CLASS, F2I, F2U, I2F, U2F, NOPS };
static const char* NAME[] = {"fadd", "fsub", "fmul", "fmadd", "fmsub", "fnmsub", "fnmadd", "fdiv",
    "fsqrt", "fsgnj", "fsgnjn", "fsgnjx", "fmin", "fmax", "feq", "flt", "fle", "fclass", "fcvt.w.s",
    "fcvt.wu.s", "fcvt.s.w", "fcvt.s.wu"};
static const uint32_t QNAN = 0x7FC00000u;
enum { NX = 1, UF = 2, OF = 4, DZ = 8, NV = 16 };
static const int RMM = 4;

static Vfpu_unit* m;
static uint64_t nops = 0, nerr = 0;
static std::mt19937_64 rng(2026);

static float f(uint32_t u) { float x; memcpy(&x, &u, 4); return x; }
static uint32_t u(float x) { uint32_t r; memcpy(&r, &x, 4); return r; }
static bool nan(uint32_t x) { return (x & 0x7FFFFFFF) > 0x7F800000; }
static bool snan(uint32_t x) { return nan(x) && !(x & 0x400000); }
static bool inf(uint32_t x) { return (x & 0x7FFFFFFF) == 0x7F800000; }
static bool zero(uint32_t x) { return (x & 0x7FFFFFFF) == 0; }

struct Ref { uint32_t r; int fl; };

static int host_mode(int rm) {
    static const int M[] = {FE_TONEAREST, FE_TOWARDZERO, FE_DOWNWARD, FE_UPWARD, FE_TONEAREST};
    return M[rm];
}
static int host_flags() {
    int e = fetestexcept(FE_ALL_EXCEPT), r = 0;
    if (e & FE_INEXACT) r |= NX;
    if (e & FE_UNDERFLOW) r |= UF;
    if (e & FE_OVERFLOW) r |= OF;
    if (e & FE_DIVBYZERO) r |= DZ;
    if (e & FE_INVALID) r |= NV;
    return r;
}

// One host operation in host rounding mode hm. x * y + z (fma), x / y, or sqrt(x).
static __attribute__((noinline)) Ref host(int kind, uint32_t x, uint32_t y, uint32_t z, int hm) {
    volatile float a = f(x), b = f(y), c = f(z), r;
    fesetround(hm); feclearexcept(FE_ALL_EXCEPT);
    switch (kind) {
    case 0: r = fmaf(a, b, c); break;
    case 1: r = a / b; break;
    case 2: r = __builtin_sqrtf(a); break;
    case 3: r = a + b; break;
    default: r = a * b; break;
    }
    int fl = host_flags();
    fesetround(FE_TONEAREST);
    return {u(r), fl};
}

// Is the exact result the midpoint d of two neighbouring floats? (doubles hold everything
// involved exactly: a product of two floats, and d times a divisor.)
static __attribute__((noinline)) bool tie(int kind, uint32_t x, uint32_t y, uint32_t z, double d) {
    volatile double a = f(x), b = f(y), c = f(z);
    if (kind == 1) return d * b == a;
    if (kind == 2) return false;              // a square root is never a midpoint
    if (kind == 3) { c = b; b = 1.0; }
    if (kind == 4) c = 0.0;
    volatile double p = a * b, s = p + c, bb = s - p, e = (p - (s - bb)) + (c - bb);   // two-sum
    return s == d && e == 0.0;
}

static Ref arith(int kind, uint32_t x, uint32_t y, uint32_t z, int rm) {
    Ref r = host(kind, x, y, z, host_mode(rm));
    if (rm == RMM && (r.fl & NX) && !(r.fl & OF)) {
        uint32_t t = host(kind, x, y, z, FE_TOWARDZERO).r;
        uint32_t w = t + 1;                   // the neighbour away from zero (same sign)
        if (!inf(w) && tie(kind, x, y, z, ((double)f(t) + (double)f(w)) / 2)) r.r = w;
    }
    if (nan(r.r)) r.r = QNAN;
    return r;
}

static double rint_mode(double d, int rm) {   // exact: |d| < 2^129, fraction bits fit a double
    double fl = floor(d), fr = d - fl;
    switch (rm) {
    case 0: return (fr > 0.5 || (fr == 0.5 && fmod(fl, 2.0) != 0.0)) ? fl + 1 : fl;
    case 1: return trunc(d);
    case 2: return fl;
    case 3: return ceil(d);
    default: return d < 0 ? -floor(-d + 0.5) : floor(d + 0.5);
    }
}

static Ref ref(int op, uint32_t a, uint32_t b, uint32_t c, int rm) {
    const uint32_t S = 0x80000000u;
    switch (op) {
    case ADD: return arith(3, a, b, 0, rm);
    case SUB: if (nan(b)) return {QNAN, (snan(a) || snan(b)) ? NV : 0};
              return arith(3, a, b ^ S, 0, rm);
    case MUL: return arith(4, a, b, 0, rm);
    case MADD: case MSUB: case NMSUB: case NMADD: {
        bool iz = (inf(a) && zero(b)) || (zero(a) && inf(b));
        if (iz || nan(a) || nan(b) || nan(c))
            return {QNAN, (iz || snan(a) || snan(b) || snan(c)) ? NV : 0};
        return arith(0, (op == NMSUB || op == NMADD) ? a ^ S : a, b, (op == MSUB || op == NMADD) ? c ^ S : c, rm);
    }
    case DIV: return arith(1, a, b, 0, rm);
    case SQRT: return arith(2, a, 0, 0, rm);
    case SGNJ:  return {(a & ~S) | (b & S), 0};
    case SGNJN: return {(a & ~S) | (~b & S), 0};
    case SGNJX: return {a ^ (b & S), 0};
    case MIN: case MAX: {
        int fl = (snan(a) || snan(b)) ? NV : 0;
        if (nan(a) && nan(b)) return {QNAN, fl};
        if (nan(a)) return {b, fl};
        if (nan(b)) return {a, fl};
        if (zero(a) && zero(b)) return {op == MIN ? (a | b) : (a & b), fl};
        bool lt = f(a) < f(b);
        return {(op == MIN) == lt ? a : b, fl};
    }
    case EQ: return {(uint32_t)(!nan(a) && !nan(b) && f(a) == f(b)), (snan(a) || snan(b)) ? NV : 0};
    case LT: return {(uint32_t)(!nan(a) && !nan(b) && f(a) < f(b)), (nan(a) || nan(b)) ? NV : 0};
    case LE: return {(uint32_t)(!nan(a) && !nan(b) && f(a) <= f(b)), (nan(a) || nan(b)) ? NV : 0};
    case CLASS: {
        bool s = a >> 31; int k;
        uint32_t e = (a >> 23) & 0xFF, fr = a & 0x7FFFFF;
        if (nan(a)) k = snan(a) ? 8 : 9;
        else if (inf(a)) k = s ? 0 : 7;
        else if (e) k = s ? 1 : 6;
        else if (fr) k = s ? 2 : 5;
        else k = s ? 3 : 4;
        return {1u << k, 0};
    }
    case F2I: case F2U: {
        double lo = op == F2I ? -2147483648.0 : 0.0, hi = op == F2I ? 2147483647.0 : 4294967295.0;
        uint32_t vlo = op == F2I ? 0x80000000u : 0u, vhi = op == F2I ? 0x7FFFFFFFu : 0xFFFFFFFFu;
        if (nan(a)) return {vhi, NV};
        if (inf(a)) return {(a >> 31) ? vlo : vhi, NV};
        double d = f(a), r = rint_mode(d, rm);
        if (r < lo) return {vlo, NV};
        if (r > hi) return {vhi, NV};
        return {(uint32_t)(int64_t)r, r != d ? NX : 0};
    }
    default: {                                 // int -> float: exact in double, then round once
        double d = op == I2F ? (double)(int32_t)a : (double)a;
        fesetround(host_mode(rm)); feclearexcept(FE_ALL_EXCEPT);
        volatile double vd = d; volatile float r = (float)vd;
        int fl = host_flags();
        if (rm == RMM && (fl & NX)) {
            fesetround(FE_TOWARDZERO);
            volatile float t = (float)vd;
            fesetround(FE_TONEAREST);
            uint32_t w = u(t) + 1;
            if (((double)t + (double)f(w)) / 2 == d) r = f(w);
        }
        fesetround(FE_TONEAREST);
        return {u(r), fl};
    }
    }
}

static int latency(int op) {
    if (op <= NMADD) return 5;
    if (op <= SQRT) return 9;
    if (op == I2F || op == U2F) return 3;
    return 2;
}

static void tick() { m->clk = 0; m->eval(); m->clk = 1; m->eval(); }

static void fail(const char* what, int op, int rm, uint32_t a, uint32_t b, uint32_t c, Ref e) {
    if (nerr++ < 40)
        printf("FAIL %s %s rm=%d a=%08x b=%08x c=%08x got=%08x/%02x exp=%08x/%02x\n", what, NAME[op], rm,
               a, b, c, m->result, m->flags, e.r, e.fl);
}

// One op, from an idle cycle; junk on the inputs while busy (it must be ignored).
static void run(int op, int rm, uint32_t a, uint32_t b, uint32_t c) {
    Ref e = ref(op, a, b, c, rm);
    m->start = m->sel = 1; m->kill = 0; m->op = op; m->rm = rm; m->a = a; m->b = b; m->c = c;
    m->clk = 0; m->eval();
    if (m->busy || m->valid) fail("busy at start", op, rm, a, b, c, e);
    tick();
    int lat = latency(op);
    for (int k = 2; k <= lat; k++) {
        m->start = k & 1; m->sel = (k >> 1) & 1; m->op = (op + k) % NOPS; m->rm = k % 5; m->a = ~a; m->b = a ^ 0x5A5A5A5A; m->c = ~c;
        m->clk = 0; m->eval();
        if (!m->busy || m->valid != (k == lat)) fail("latency", op, rm, a, b, c, e);
        if (k == lat) {
            if (m->result != e.r) fail("result", op, rm, a, b, c, e);
            else if (m->flags != e.fl) fail("flags", op, rm, a, b, c, e);
        } else if (m->result || m->flags) fail("result/flags before valid", op, rm, a, b, c, e);
        tick();
    }
    m->start = 0; m->clk = 0; m->eval();
    if (m->busy || m->valid || m->result) fail("not idle after", op, rm, a, b, c, e);
    nops++;
}

static bool uses_rm(int op) { return op <= SQRT || op >= F2I; }
static void modes(int op, uint32_t a, uint32_t b, uint32_t c) {
    for (int rm = 0; rm < (uses_rm(op) ? 5 : 1); rm++) run(op, rm, a, b, c);
}

static uint32_t rnd() {      // random floats weighted towards the interesting encodings
    uint32_t x = (uint32_t)rng();
    switch (rng() % 8) {
    case 0: return x;
    case 1: return (x & 0x807FFFFF);                                             // subnormal
    case 2: return (x & 0x807FFFFF) | ((1 + rng() % 26) << 23);                  // tiny normal
    case 3: return (x & 0x807FFFFF) | ((229 + rng() % 26) << 23);                // huge
    case 4: return (x & 0x80000000) | ((uint32_t)(rng() % 255) << 23) | ((rng() & 1) ? 0x7FFFFF >> (rng() % 23) : 1u << (rng() % 23));
    case 5: return (x & 0xFF800000) | ((x & 0x7FFFFF) & ~((1u << (rng() % 23)) - 1));   // few set bits
    default: return (x & 0x807FFFFF) | ((115 + rng() % 25) << 23);               // near 1
    }
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    m = new Vfpu_unit;
    uint64_t n = argc > 1 ? strtoull(argv[1], 0, 0) : 100000;
    m->clk = 0; m->reset = 1; m->start = 0; m->sel = 0; m->kill = 0;
    tick(); tick(); m->reset = 0;

    // A killed start runs nothing; a reset in any cycle of an operation leaves nothing behind.
    for (int op = 0; op < NOPS; op++)
        for (int after = 0; after < 10; after++) {
            m->start = m->sel = 1; m->kill = after == 0; m->op = op; m->rm = 0;
            m->a = m->b = m->c = 0x40400000; tick();
            m->start = m->sel = 0; m->kill = 0; m->clk = 0; m->eval();
            if (after == 0) {
                if (m->busy || m->valid) { printf("FAIL %s: a killed start ran\n", NAME[op]); nerr++; }
            } else {
                for (int i = 1; i < after; i++) tick();
                m->reset = 1; tick(); m->reset = 0; m->clk = 0; m->eval();
                if (m->busy || m->valid) { printf("FAIL %s: alive after a reset\n", NAME[op]); nerr++; }
            }
            run(DIV, 0, 0x3F800000, 0x40400000, 0);
            run(MADD, 0, 0x3FC00001, 0x40400003, 0x3E800005);
        }

    // Edge values: all pairs, and all triples of a smaller set, in every mode.
    std::vector<uint32_t> E = {0, 1, 2, 3, 0x3FFFFF, 0x400000, 0x7FFFFE, 0x7FFFFF, 0x800000, 0x800001, 0xFFFFFF, 0x1000000,
        0x33800000, 0x33800001, 0x34000000, 0x3EFFFFFF, 0x3F000000, 0x3F000001, 0x3F7FFFFF, 0x3F800000, 0x3F800001,
        0x3FC00000, 0x40000000, 0x40200000, 0x40400000, 0x4B000000, 0x4B000001, 0x4B7FFFFF, 0x4B800000, 0x4EFFFFFF, 0x4F000000,
        0x4F000001, 0x4F7FFFFF, 0x4F800000, 0x7E800000, 0x7F000000, 0x7F7FFFFE, 0x7F7FFFFF, 0x7F800000, 0x7F800001,
        0x7FBFFFFF, 0x7FC00000, 0x7FFFFFFF, 0x1FFFFFFF, 0x20000000, 0x5F000000, 0x00D55555, 0x3EAAAAAB};
    std::vector<uint32_t> T = {0, 1, 0x7FFFFF, 0x800000, 0x33800000, 0x3F7FFFFF, 0x3F800000, 0x3F800001, 0x4B800000, 0x7F7FFFFF,
        0x7F800000, 0x7F800001, 0x7FC00000, 0x1FFFFFFF, 0x20000000, 0x40400000};
    size_t ne = E.size(), nt = T.size();
    for (size_t i = 0; i < ne; i++) E.push_back(E[i] | 0x80000000u);
    for (size_t i = 0; i < nt; i++) T.push_back(T[i] | 0x80000000u);
    for (int op = 0; op < NOPS; op++)
        for (uint32_t a : E) {
            if (op == SQRT || op >= CLASS) { modes(op, a, 0, 0); continue; }
            for (uint32_t b : E) modes(op, a, b, a ^ b);
        }
    for (int op = MADD; op <= NMADD; op++)
        for (uint32_t a : T) for (uint32_t b : T) for (uint32_t c : T) modes(op, a, b, c);
    // Sweeps: every distance between product and addend, results across the subnormal boundary,
    // square roots over the whole significand range at both exponent parities.
    auto sig = [] { uint32_t r = rng(); return (r & 0x807FFFFF) | ((r >> 23 & 7) ? 0 : 0x7FFFFF); };
    for (int d = -60; d <= 110; d++)
        for (int i = 0; i < 40; i++)
            for (int op = MADD; op <= NMADD; op++)
                modes(op, sig() | 127u << 23, sig() | 127u << 23, sig() | (uint32_t)(127 + d) << 23);
    for (int e = -30; e <= 4; e++)
        for (int i = 0; i < 400; i++) {
            modes(MUL, sig() | 50u << 23, sig() | (uint32_t)(77 + e) << 23, 0);
            modes(DIV, sig() | 40u << 23, sig() | (uint32_t)(167 - e) << 23, 0);
        }
    for (uint32_t s = 0; s < 0x1000000; s += 1021) modes(SQRT, 0x3F800000u + s, 0, 0);
    for (uint32_t s = 1; s < 0x800000; s += 4093) modes(SQRT, s, 0, 0);
    printf("edge ops: %llu errs=%llu\n", (unsigned long long)nops, (unsigned long long)nerr);

    // Random, plus cases aimed at cancellation, ties and the subnormal boundary.
    for (uint64_t i = 0; i < n; i++)
        for (int op = 0; op < NOPS; op++) {
            uint32_t a = rnd(), b = rnd(), c = rnd();
            switch (rng() % 8) {
            case 0: if (op <= SUB) b = a + (uint32_t)(rng() % 5) - 2; else c = u(f(a) * f(b)) ^ (rng() & 1 ? 0x80000000u : 0); break;
            case 1: c = u(f(a) * f(b)) + (uint32_t)(rng() % 5) - 2; break;
            case 2: if (op == DIV) a = u(f(b) * f(c)); else if (op == SQRT) a = u(f(c) * f(c)); break;
            case 3: if (op >= I2F) a = (uint32_t)rng() >> (rng() % 32);
                    else if (op >= F2I) a = u((float)(int32_t)(rng() >> (32 + rng() % 32)) + 0.5f * (float)(rng() % 4)); break;
            default: break;
            }
            run(op, uses_rm(op) ? rng() % 5 : 0, a, b, c);
        }
    printf("TOTAL ops=%llu errs=%llu\n", (unsigned long long)nops, (unsigned long long)nerr);
    delete m;
    return nerr ? 1 : 0;
}
