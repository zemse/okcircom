pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    var arr[-1];
    o <== a;
}

component main = T();
