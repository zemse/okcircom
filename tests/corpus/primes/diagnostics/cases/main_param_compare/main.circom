pragma circom 2.0.0;
template T(n) {
    signal input a;
    signal output c;
    assert(n < 2**200);
    c <== a;
}

component main = T(2**252);
