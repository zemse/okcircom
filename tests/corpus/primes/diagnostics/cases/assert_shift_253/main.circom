pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    assert((1 << 253) != 0);
    c <== a;
}

component main = T();
