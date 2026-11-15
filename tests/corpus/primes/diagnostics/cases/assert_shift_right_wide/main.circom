pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    assert((2**250 >> 249) == 2);
    c <== a;
}

component main = T();
