pragma circom 2.2.3;
template T(c, n) {
    signal input a;
    signal output o;
    o <== a * c[n];
}
component main = T([1, 2], 2);
