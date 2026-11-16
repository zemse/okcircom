pragma circom 2.2.3;
template T() {
    signal input {max} a;
    signal output c;
    assert(a.max < 4);
    c <== a;
}
template M() {
    signal input a;
    signal output c;
    signal {max} t;
    t.max = 7;
    t <== a;
    component m = T();
    m.a <== t;
    c <== m.c;
}
component main = M();
