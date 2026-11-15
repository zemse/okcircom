pragma circom 2.2.3;
template U() {
    signal input x;
    signal output y;
    y <== x + uu;
}
template T() {
    signal input a;
    signal output o;
    component c = U();
    c.x <== a;
    o <== c.y + tt;
}
component main = T();
