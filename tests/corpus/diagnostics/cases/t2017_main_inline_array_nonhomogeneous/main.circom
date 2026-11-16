pragma circom 2.2.3;
template T(c) {
    signal input a;
    signal output o;
    o <== a * c[0][0];
}
component main {public [a]} = T([[1, 2], 3]);
