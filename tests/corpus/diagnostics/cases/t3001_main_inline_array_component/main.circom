pragma circom 2.2.3;
template U(c) {
    signal input a;
    signal output o;
    o <== a * c[5];
}
template T(c) {
    signal input a;
    signal output o;
    component u = U(c);
    u.a <== a;
    o <== u.o;
}
component main {public [a]} = T([1, 2]);
