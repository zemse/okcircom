pragma circom 2.2.3;
template A() {
    signal input a;
    signal output b;
    b <== a;
}
template T() {
    signal input x;
    signal s;
    signal r;
    (s, r) <== Nope()(x);
}
component main = T();
