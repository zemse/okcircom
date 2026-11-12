pragma circom 2.2.3;

// B03 divergence probe: compile-time shift amounts in [254, 2^64) small enough to terminate.
// Each value k[i] becomes the coefficient of output row o[i] <== k[i] * x,
// so the R1CS records the reference's compile-time result.
template ProbeShiftModerate() {
    signal input x;
    signal output o[4];
    var k[4];
    k[0] = 3 << 1048576;
    k[1] = 3 << 16777216;
    k[2] = 3 >> 16777216;
    k[3] = 7 >> 1048576;
    for (var i = 0; i < 4; i++) {
        o[i] <== k[i] * x;
    }
}

component main = ProbeShiftModerate();
