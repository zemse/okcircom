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
    component d = U();
    c.zz <== d.ww;
    o <== a;
}
component main = T();
