pragma circom 2.2.3;
template A() {
    signal input a;
    signal output o;
    o <== a;
}
template T() {
    signal input a;
    signal output o;
    component c = A();
    c.a <== a;
    o <== c.z;
}
component main = T();
