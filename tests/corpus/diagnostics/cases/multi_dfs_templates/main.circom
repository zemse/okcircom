pragma circom 2.2.3;
template U() {
    signal input x;
    signal output y;
    var p[2];
    var q = p;
    y <== x;
}
template T() {
    signal input a;
    signal output o;
    var p[2];
    var before = p;
    component c = U();
    var after = p;
    o <== a;
}
component main = T();
