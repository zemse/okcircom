pragma circom 2.2.4;

template T() {
    signal input a;
    signal output o;
    o <== a * a;
}

component main = T();
