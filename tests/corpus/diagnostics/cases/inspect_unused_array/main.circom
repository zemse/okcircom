pragma circom 2.2.3;
template T() {
    signal input a;
    signal output o;
    signal u[3];
    o <== a * a;
}
component main = T();
