pragma circom 2.2.3;
template V() {
    signal input x;
    var p[2];
    var y = p;
}
template T() {
    signal input a;
    signal output o;
    var q = 1;
    o <== a;
}
component main = T();
