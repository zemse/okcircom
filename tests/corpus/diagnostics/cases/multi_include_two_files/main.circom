pragma circom 2.2.3;
include "lib.circom";
template T() {
    signal input a;
    signal output o;
    var p[2];
    var before = p;
    component c = U();
    c.x <== a;
    var after = p;
    o <== c.y;
}
component main = T();
