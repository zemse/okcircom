pragma circom 2.2.3;
template A() {
    signal input a[3];
    signal output o;
    o <== a[0];
}
template T() {
    signal input a[2];
    signal output o;
    component c = A();
    c.a <== a;
    o <== c.o;
}
component main = T();
