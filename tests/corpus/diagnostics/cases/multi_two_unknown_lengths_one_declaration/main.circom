pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    var x[a][a + 1];
    o <== a;
}
component main = T();
