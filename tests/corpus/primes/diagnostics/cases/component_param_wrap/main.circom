pragma circom 2.0.0;
template U(n) {
    signal input a;
    signal output c;
    signal s[n % 4 + 1];
    s[0] <== a;
    c <== s[0];
}
template T() {
    signal input a;
    signal output c;
    component u = U(-1);
    u.a <== a;
    c <== u.c;
}

component main = T();
