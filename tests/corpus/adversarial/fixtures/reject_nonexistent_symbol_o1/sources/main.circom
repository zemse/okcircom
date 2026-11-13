pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    o <== a * b;
}

component main = T();
