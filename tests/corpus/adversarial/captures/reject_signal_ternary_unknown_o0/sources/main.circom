pragma circom 2.2.3;

template T() {
    signal input a;
    signal input b;
    signal output o;
    o <== a == 1 ? a : b;
}

component main = T();
