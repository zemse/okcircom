pragma circom 2.2.3;
template T() {
    signal input a[2];
    signal output c;
    var i;
    c <== a[i] * 2;
}
component main = T();
