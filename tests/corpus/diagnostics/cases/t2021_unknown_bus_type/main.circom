pragma circom 2.2.3;
template T(m) {
    y acc[m];
    signal input x;
    signal output o;
    o <== x;
}
component main = T(2);
