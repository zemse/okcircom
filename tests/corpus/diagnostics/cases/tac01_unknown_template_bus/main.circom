pragma circom 2.2.3;
template A() {
    signal input a;
    signal output b;
    b <== a;
}
template T() {
    signal input x;
    signal s <== Pt()(x);
}
bus Pt() {
    signal x;
}
component main = T();
