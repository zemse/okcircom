pragma circom 2.2.3;

// Bitwise operators, complement and shifts at the 253/254 and negative-amount boundaries.
// Each value k[i] becomes the coefficient of output row o[i] <== k[i] * x,
// so the R1CS records the reference's compile-time result.
template ArithBitwiseShift() {
    signal input x;
    signal output o[19];
    var k[19];
    k[0] = 0xF0 & 0x3C;
    k[1] = 0xF0 | 0x0F;
    k[2] = 0xFF ^ 0x0F;
    k[3] = ~0;
    k[4] = ~5;
    k[5] = -1 & 0xFF;
    k[6] = -1 | 0;
    k[7] = -1 ^ -1;
    k[8] = 1 << 253;
    k[9] = 1 << 254;
    k[10] = 3 << 255;
    k[11] = 3 << 1000;
    k[12] = 0xFF >> 4;
    k[13] = 6 << -1;
    k[14] = 1 >> -253;
    k[15] = -1 >> 1;
    k[16] = -1 << 1;
    k[17] = 5 >> 300;
    k[18] = (1 << 253) >> 253;
    for (var i = 0; i < 19; i++) {
        o[i] <== k[i] * x;
    }
}

component main = ArithBitwiseShift();
