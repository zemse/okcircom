pragma circom 2.2.3;

// Integer division and remainder on values the reference reads as negative, powers and field division.
template IntDivSigned() {
    signal input x;
    signal output o[10];
    var k[10];
    k[0] = -7 \ 2;
    k[1] = 7 \ -2;
    k[2] = -7 % 3;
    k[3] = 7 % -3;
    k[4] = 2 ** 253;
    k[5] = 2 ** 254;
    k[6] = (-2) ** 3;
    k[7] = 3 ** 0;
    k[8] = 0 ** 0;
    k[9] = 1 / 3;
    for (var i = 0; i < 10; i++) {
        o[i] <== k[i] * x;
    }
}

component main = IntDivSigned();
