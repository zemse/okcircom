pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    var x = 2;
    o <== a * x[0];
}

component main = T();
