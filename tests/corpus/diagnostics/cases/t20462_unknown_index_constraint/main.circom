pragma circom 2.2.3;
template T() {
    signal input a;
    signal input b[2];
    signal output o;
    o <== b[a];
}
component main = T();
