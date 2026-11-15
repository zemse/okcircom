pragma circom 2.2.3;
template U() {
    signal input a;
    signal output o;
    o <== a * a;
}
component main = U();
