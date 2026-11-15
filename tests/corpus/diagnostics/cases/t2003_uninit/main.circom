pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    var x;
    o <== a * x;
}
component main = T();
