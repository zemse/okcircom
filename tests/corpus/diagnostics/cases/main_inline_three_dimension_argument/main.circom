pragma circom 2.2.3;
template T(c) {
    signal input a[2];
    signal output o;
    o <== a[0] * c[1][1][0] + a[1] * c[0][0][1];
}
component main {public [a]} = T([[[1, 2], [3, 4]], [[5, 6], [7, 8]]]);
