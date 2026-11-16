pragma circom 2.2.3;
template V(d) {
    signal input a;
    signal output o;
    o <== a * d[1][3];
}
template U(c) {
    signal input a;
    signal output o;
    component v = V([c, c]);
    v.a <== a;
    o <== v.o;
}
template T() {
    signal input a;
    signal output o;
    component u = U([1, 2]);
    u.a <== a;
    o <== u.o;
}
component main = T();
