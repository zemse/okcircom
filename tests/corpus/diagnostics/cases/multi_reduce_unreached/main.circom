pragma circom 2.2.3;
template U() {
    signal input x;
    signal output y;
    y <== x;
}
template V() {
    signal input x;
    component c = U();
    c.zz <== x;
}
template T() {
    signal input a;
    signal output o;
    var p[2];
    var y = p;
    o <== a;
}
component main = T();
