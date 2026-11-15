pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    var x[3] = [1, 2];
    o <== a * x[1];
}
component main = T();
