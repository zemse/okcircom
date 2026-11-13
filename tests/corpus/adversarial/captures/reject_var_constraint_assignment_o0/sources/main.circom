pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    var v;
    v <== a;
    o <== a * a;
}

component main = T();
