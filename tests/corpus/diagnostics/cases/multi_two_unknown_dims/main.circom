pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    var x[a];
    var y[a + 1];
    o <== a;
}
component main = T();
