pragma circom 2.2.3;
template T() {
    signal input x;
    signal output o;
    o += x;
}
component main = T();
