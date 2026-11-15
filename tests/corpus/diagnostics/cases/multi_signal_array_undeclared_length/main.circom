pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    signal x[zz];
    o <== a;
}
component main = T();
