pragma circom 2.2.3;

// B03 divergence probe: compile-time right shift by 2^64.
// Each value k[i] becomes the coefficient of output row o[i] <== k[i] * x,
// so the R1CS records the reference's compile-time result.
template ProbeShiftRight2Pow64() {
    signal input x;
    signal output o[1];
    var k[1];
    k[0] = 3 >> 18446744073709551616;
    for (var i = 0; i < 1; i++) {
        o[i] <== k[i] * x;
    }
}

component main = ProbeShiftRight2Pow64();
