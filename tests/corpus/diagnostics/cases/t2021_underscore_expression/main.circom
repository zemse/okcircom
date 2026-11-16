pragma circom 2.2.3;
template T() {
    signal input x;
    signal output o;
    o <== x + _;
}
component main = T();
