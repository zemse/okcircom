pragma circom 2.2.3;
bus B(n) {
    signal x;
}
template A() {
    signal input a;
}
template T() {
    signal input a;
    signal output o;
    component c = A();
    B(c) b;
    o <== a;
}
component main = T();
