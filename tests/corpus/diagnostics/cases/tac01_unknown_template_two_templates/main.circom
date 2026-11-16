pragma circom 2.2.3;
template A() {
    signal input a;
    signal output b;
    b <== a;
}
template T() {
    signal input x;
    signal s <== Nope()(x);
}
template U() {
    signal input y;
    signal r <== Other()(y);
}
component main = T();
