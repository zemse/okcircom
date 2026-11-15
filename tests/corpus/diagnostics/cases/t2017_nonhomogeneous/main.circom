pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    var x[2][2] = [[1, 2], 3];
    o <== a * a;
}
component main = T();
