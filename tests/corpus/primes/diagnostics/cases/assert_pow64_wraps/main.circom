pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    assert(2**64 == 4294967295);
    c <== a;
}

component main = T();
