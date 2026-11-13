pragma circom 2.2.3;

// Precedence of every binary tier against explicit parentheses.
template Prec() {
    signal input x;
    signal output o[8];
    var k[8];
    k[0] = 2 + 3 * 4 ** 2;
    k[1] = ((2 + 3) * 4) ** 2;
    k[2] = 1 << 2 + 1;
    k[3] = 6 & 3 | 8 ^ 1;
    k[4] = 1 + 2 == 3 && 4 > 3 || 0;
    k[5] = -2 ** 2;
    k[6] = !0 + ~0 & 7;
    k[7] = 10 - 3 - 2 \ 2 % 3;
    for (var i = 0; i < 8; i++) {
        o[i] <== k[i] * x;
    }
}

component main = Prec();
