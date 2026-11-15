pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    var p[2];
    if (p) {
        var y = p;
    }
    o <== a;
}
component main = T();
