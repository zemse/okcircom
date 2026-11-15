pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    var x[a];
    var p[2];
    var y = p;
    o <== a;
}
component main = T();
