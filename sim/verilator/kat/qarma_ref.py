#!/usr/bin/env python3
# Independent reference model of QARMA64-5-sigma0 (this core's PAC cipher), implemented from
# the Avanzi-2016 algorithm (docs/2016-444.pdf, Appendix A.1) and cross-checked against the
# RTL's documented structure (src/rtl/qarma64.sv header).
#
# Purpose: it is validated to reproduce the paper's PUBLISHED test vector (v1), which makes it
# an external correctness oracle; it is then used to derive the second KAT vector (v2) in
# qarma64_tb.sv. Two independent implementations (this and the RTL) agree on v2. Unlike the
# earlier deleted search script, this model matches the published vector exactly.
#
# Run:  python3 qarma_ref.py   (prints v1 validation + v2). Not part of `make test`.

SBOX = [0,14,2,10,9,15,8,11,6,4,3,7,13,12,1,5]
TAU  = [0,11,6,13,10,1,12,7,5,14,3,8,15,4,9,2]         # ShuffleCells (tau)
H    = [6,5,14,15,0,1,2,3,7,12,13,4,8,9,10,11]          # tweak cell permutation (h)
LFSR_CELLS = {0,1,3,4,8,11,13}
RC = [0x0000000000000000, 0x13198A2E03707344, 0xA4093822299F31D0,
      0x082EFA98EC4E6C89, 0x452821E638D01377]
ALPHA = 0xC0AC29B7C97C50DD
MASK = (1<<64)-1

def to_n(x):  return [(x >> ((15-i)*4)) & 0xF for i in range(16)]  # n[0]=MSB nibble
def fr_n(n):  return sum(n[i] << ((15-i)*4) for i in range(16))
def subcells(x): return fr_n([SBOX[c] for c in to_n(x)])

def shuffle(x):
    n = to_n(x); return fr_n([n[TAU[i]] for i in range(16)])
def inv_shuffle(x):
    n = to_n(x); o = [0]*16
    for i in range(16): o[TAU[i]] = n[i]
    return fr_n(o)

def rho(v):  return ((v<<1)|(v>>3)) & 0xF   # multiply by X in F2[X]/(X^4+1) = rotate-left-1
def rho2(v): return rho(rho(v))
def mix(x):
    n = to_n(x); m = [0]*16
    for c in range(4):
        v0,v1,v2,v3 = n[c],n[c+4],n[c+8],n[c+12]
        m[c]    = rho(v1) ^ rho2(v2) ^ rho(v3)
        m[c+4]  = rho(v0) ^ rho(v2)  ^ rho2(v3)
        m[c+8]  = rho2(v0)^ rho(v1)  ^ rho(v3)
        m[c+12] = rho(v0) ^ rho2(v1) ^ rho(v2)
    return fr_n(m)

def perm_tweak(x):
    n = to_n(x); return fr_n([n[H[i]] for i in range(16)])
def inv_perm_tweak(x):
    n = to_n(x); o = [0]*16
    for i in range(16): o[H[i]] = n[i]
    return fr_n(o)
def lfsr(v):     # {v0^v1, v3, v2, v1}
    b = [(v>>k)&1 for k in range(4)]; return ((b[0]^b[1])<<3)|(b[3]<<2)|(b[2]<<1)|b[1]
def inv_lfsr(v): # {v2, v1, v0, v3^v0}
    b = [(v>>k)&1 for k in range(4)]; return (b[2]<<3)|(b[1]<<2)|(b[0]<<1)|(b[3]^b[0])
def update_tweak(t):
    n = to_n(perm_tweak(t))
    for i in LFSR_CELLS: n[i] = lfsr(n[i])
    return fr_n(n)
def inv_update_tweak(t):
    n = to_n(t)
    for i in LFSR_CELLS: n[i] = inv_lfsr(n[i])
    return inv_perm_tweak(fr_n(n))

def omega(w):
    ror1 = ((w>>1)|((w&1)<<63)) & MASK
    return ror1 ^ (w>>63)

def qarma(P, T, w0, k0):
    st = (P ^ w0) & MASK; tk = T & MASK; w1 = omega(w0)
    for i in range(5):                                    # forward i=0..4
        tmp = st ^ k0 ^ RC[i] ^ tk
        if i != 0: tmp = mix(shuffle(tmp))               # i=0 is a short round
        st = subcells(tmp); tk = update_tweak(tk)
    st = subcells(mix(shuffle(st ^ w1 ^ tk)))            # central: R(w1+T)
    st = inv_shuffle(mix(shuffle(st)) ^ k0)              # central: reflector (k1=k0)
    st = (inv_shuffle(mix(subcells(st))) ^ w0 ^ tk) & MASK  # central: Rbar(w0+T)
    for i in range(5):                                    # backward i=4..0
        tk = inv_update_tweak(tk)
        tmp = subcells(st)
        if i != 4: tmp = inv_shuffle(mix(tmp))            # i=4 here is the short round (spec i=0)
        st = (tmp ^ k0 ^ RC[4-i] ^ ALPHA ^ tk) & MASK
    return (st ^ w1) & MASK

if __name__ == "__main__":
    # v1: paper Appendix A.1 (external ground truth)
    v1 = qarma(0xfb623599da6e8127, 0x477d469dec0b8762,
               0x84be85ce9804e94b, 0xec2802d4e0a488e9)
    ok = (v1 == 0x3ee99a6c82af0c38)
    print("v1 (paper): %016x  %s" % (v1, "PASS" if ok else "FAIL"))
    assert ok, "model does not match the published vector -- do not trust derived vectors"
    # v2: independent second vector (also asserted against the RTL in qarma64_tb.sv)
    v2 = qarma(0x0123456789abcdef, 0xfedcba9876543210,
               0x0f1e2d3c4b5a6978, 0x8796a5b4c3d2e1f0)
    print("v2 (derived): %016x" % v2)
    assert v2 == 0xdf3817e1ace6fb25
