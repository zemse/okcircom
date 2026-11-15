pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    assert(~0 == 2**254 - 1);
    c <== a;
}

component main = T();
