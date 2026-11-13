pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    var v;
    o <== a * v;
}

component main = T();
