pragma circom 2.2.3;
template T() {
    signal input a[2];
    signal output o;
    var i[2] = [0, 1];
    o <== a[i];
}
component main = T();
