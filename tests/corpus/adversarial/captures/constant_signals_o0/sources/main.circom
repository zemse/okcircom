pragma circom 2.2.3;

// Signals fixed to constants, zero products and self-cancelling sums.
template Constants() {
    signal input a;
    signal c;
    signal z;
    signal output o[4];
    c <== 5;
    z <== a * 0;
    o[0] <== c * a;
    o[1] <== a - a + 7;
    o[2] <== z + c;
    o[3] <== -a;
}

component main = Constants();
