pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    signal output p;
    o <== a * a;
}

component main = T();
