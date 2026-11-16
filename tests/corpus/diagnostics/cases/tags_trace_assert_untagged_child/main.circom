pragma circom 2.2.3;
template Check(n) {
    signal input a;
    assert(n < 2);
}
template T() {
    signal input {max} a;
    signal output c;
    component k = Check(a.max);
    k.a <== a;
    c <== a;
}
template M() {
    signal input a;
    signal output c;
    signal {max} t;
    t.max = 5;
    t <== a;
    component m = T();
    m.a <== t;
    c <== m.c;
}
component main = M();
