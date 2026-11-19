pragma circom 2.2.3;
template A() {
    signal input a;
    signal input b;
    signal output o;
    o <== a * b;
}
template T(c) {
    signal input a;
    signal output o;
    component d = A();
    d.a <== a;
    o <== a * c[1];
}
template M() {
    signal input a;
    signal output o;
    component t = T([1, 2]);
    t.a <== a;
    o <== t.o;
}
component main = M();
