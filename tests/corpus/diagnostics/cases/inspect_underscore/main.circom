pragma circom 2.2.3;
template A() {
    signal input a;
    signal output o;
    signal output p;
    o <== a * a;
    p <== a + 1;
}
template T() {
    signal input a;
    signal output o;
    component c = A();
    c.a <== a;
    o <== c.o;
    _ <== c.p;
}
component main = T();
