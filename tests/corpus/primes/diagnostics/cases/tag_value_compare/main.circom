pragma circom 2.0.0;
template T() {
    signal input {max} a;
    signal output c;
    assert(a.max > 0);
    c <== a;
}
template M() {
    signal input a;
    signal output c;
    signal {max} t;
    t.max = 2**253;
    t <== a;
    component m = T();
    m.a <== t;
    c <== m.c;
}

component main = M();
