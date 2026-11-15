pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    signal unused;
    o <== a * a;
}
component main = T();
