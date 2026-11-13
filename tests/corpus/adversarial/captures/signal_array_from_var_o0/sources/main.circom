pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o[2];
    var v[2] = [1, 2];
    o <== v;
}

component main = T();
