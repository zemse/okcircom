pragma circom 2.2.3;
template T() {
    signal input a[2];
    signal output o;
    a === 1;
    o <== a[0];
}
component main = T();
