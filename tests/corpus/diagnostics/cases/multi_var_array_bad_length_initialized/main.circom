pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    var p[2];
    var x[p] = [1, 2];
    o <== a;
}
component main = T();
