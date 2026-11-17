pragma circom 2.2.3;
template T() {
    var n;
    signal input a[n];
    signal output c;
    c <== a[0];
}
component main = T();
