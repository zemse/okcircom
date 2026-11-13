pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    var x = 2;
    _ <== x;
    o <== a * a;
}

component main = T();
