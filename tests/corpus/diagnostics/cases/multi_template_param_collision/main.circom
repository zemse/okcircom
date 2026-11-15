pragma circom 2.2.3;
template T(n, n, m, m) {
    signal input a;
    signal output o;
    o <== a + zz;
}
component main = T(1, 1, 1, 1);
