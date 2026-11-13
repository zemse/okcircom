pragma circom 2.2.3;

template T() {
    signal input a;
    signal output o;
    var k = missing(2);
    o <== a * k;
}

component main = T();
