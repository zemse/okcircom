pragma circom 2.2.3;
template U(c) {
    signal input a;
    signal output o;
    o <== a * c[2];
}
template T() {
    signal input a;
    component u = U([1, 2]);
    u.a <== a;
}
component main = T();
