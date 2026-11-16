pragma circom 2.2.3;
template T() {
    signal input {max} a;
    signal output c;
    var x[3];
    x = [a.max, 1];
    c <== a * x[0];
}
template M() {
    signal input a;
    signal output c;
    signal {max} t;
    t.max = 2;
    t <== a;
    component m = T();
    m.a <== t;
    c <== m.c;
}
component main = M();
