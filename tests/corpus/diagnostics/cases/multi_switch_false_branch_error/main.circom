pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    var p[2];
    var y = 1 ? 1 : p + 1;
    var z = p;
    o <== a;
}
component main = T();
