pragma circom 2.2.3;
template T() {
    signal input a;
    signal output c;
    var arr[m];
    c <== a;
}
component main = T();
