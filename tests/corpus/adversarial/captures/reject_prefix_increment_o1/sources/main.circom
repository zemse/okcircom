pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    var i = 0;
    ++i;
    o <== a * i;
}

component main = T();
