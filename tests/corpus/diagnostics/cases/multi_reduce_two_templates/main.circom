pragma circom 2.2.3;
template U() {
    signal input x;
    signal output y;
    y <== x;
}
template V() {
    signal input x;
    signal output y;
    component c = U();
    c.zz <== x;
    y <== x;
}
template T() {
    signal input a;
    signal output o;
    component c = U();
    c.ww <== a;
    o <== a;
}
component main = T();
