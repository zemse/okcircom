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
    c.zz <== a;
    c.ww <== a;
    var p[2];
    var y = p;
    o <== a;
}
component main = T();
