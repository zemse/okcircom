pragma circom 2.2.3;
template A() {
    signal input a;
}
template B() {
    signal input a;
}
template T() {
    signal input a;
    signal output o;
    component c[2];
    c[0] = A();
    c[1] = B();
    c[0].a <== a;
    c[1].a <== a;
    o <== a;
}
component main = T();
