pragma circom 2.2.3;
template A() {
    signal input a;
    signal output b;
    b <== a;
}
template T() {
    signal input x;
    signal s[2];
    for (var i = 0; i < 2; i++) {
        s[i] <== Nope()(x);
    }
}
component main = T();
