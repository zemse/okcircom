pragma circom 2.2.0;
bus B(n) {
    signal a;
    signal b[a][a + 1];
}
template A() {
    signal input i;
}
template T() {
    signal input x;
    component c = A();
    c.nope <== x;
}
component main = T();
