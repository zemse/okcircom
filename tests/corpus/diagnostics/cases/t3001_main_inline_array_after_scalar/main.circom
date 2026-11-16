pragma circom 2.2.3;
template T(n, c) {
    signal input a;
    signal output o;
    o <== a * c[n];
}
component main = T(2, [1, 2]);
