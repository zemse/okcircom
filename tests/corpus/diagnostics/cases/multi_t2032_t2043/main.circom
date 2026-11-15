pragma circom 2.2.3;
template U() {
    signal input x;
    signal output y;
    y <== x;
}
template T() {
    signal input a;
    signal output o;
    var p[2];
    var x = p[0][1];
    component c[2];
    c[0] = U();
    c[1] = U();
    var y = c;
    o <== a;
}
component main = T();
