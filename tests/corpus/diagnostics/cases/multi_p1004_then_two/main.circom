template T() {
    signal input a;
    signal output o;
    var p[2];
    var x = p;
    var y = p;
    o <== a;
}
component main = T();
