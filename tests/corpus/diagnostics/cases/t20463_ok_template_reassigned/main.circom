pragma circom 2.2.3;
template T() {
    var m = 2;
    m = 3;
    var x[m];
    signal input a;
    signal output o;
    o <== a;
}
component main = T();
