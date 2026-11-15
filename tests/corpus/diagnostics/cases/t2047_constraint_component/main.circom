pragma circom 2.2.3;
template A() {
    signal input a;
}
template T() {
    signal input a;
    signal output o;
    component c = A();
    c === a;
    o <== a;
}
component main = T();
