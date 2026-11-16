pragma circom 2.2.3;
template T(c) {
    signal input a[c[0]];
    signal output o;
    o <== a[0] * c[1];
}
component main {public [a]} = T([2, 7]);
