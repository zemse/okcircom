pragma circom 2.2.3;
template U() {
    signal input x;
    signal output y;
    var p[x];
    y <== x;
}
template T() {
    signal input a;
    signal output o;
    var q[a];
    component c = U();
    c.x <== a;
    o <== c.y;
}
component main = T();
