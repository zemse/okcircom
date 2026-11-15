pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    var p[2];
    var q[2];
    var r = p + q;
    o <== a;
}
component main = T();
