pragma circom 2.2.3;

template Outputs() {
    signal output o;
    signal output p[2];
    o <== 3;
    p[0] <== 4;
    p[1] <== o * 2;
}

component main = Outputs();
