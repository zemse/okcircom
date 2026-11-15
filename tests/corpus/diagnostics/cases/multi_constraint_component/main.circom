pragma circom 2.2.3;
template U() {
    signal input x;
    signal output y;
    y <== x;
}
template T() {
    signal input a;
    signal output o;
    component c = U();
    signal s[2];
    c === s;
    o <== a;
}
component main = T();
