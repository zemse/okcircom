pragma circom 2.0.0;
template T(m, s) {
    signal input x;
    signal output y;
    signal unused;
    y <== x * m[1][0] + s[0];
}
component main = T([[1, 2], [3, 4]], [5]);
