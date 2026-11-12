pragma circom 2.2.3;

template ArithCompound() {
    signal input x;
    signal output o[13];
    var v = 10;
    v += 5;
    o[0] <== v * x;
    v -= 20;
    o[1] <== v * x;
    v *= 3;
    o[2] <== v * x;
    v /= 7;
    o[3] <== v * x;
    v = 100;
    v \= 7;
    o[4] <== v * x;
    v %= 5;
    o[5] <== v * x;
    v <<= 4;
    o[6] <== v * x;
    v >>= 2;
    o[7] <== v * x;
    v &= 6;
    o[8] <== v * x;
    v |= 9;
    o[9] <== v * x;
    v ^= 3;
    o[10] <== v * x;
    v **= 3;
    o[11] <== v * x;
    v++;
    v--;
    v--;
    o[12] <== v * x;
}

component main = ArithCompound();
