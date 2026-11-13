pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    var signal = 2;
    o <== a * a;
}

component main = T();
