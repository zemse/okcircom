pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    var x[2];
    x = 3;
    o <== a;
}
component main = T();
