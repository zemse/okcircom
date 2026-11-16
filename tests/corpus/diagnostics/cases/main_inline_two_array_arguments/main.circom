pragma circom 2.2.3;
template T(c, d) {
    signal input a;
    signal output o;
    o <== a * c[1] + d[0][1];
}
component main {public [a]} = T([1, 2], [[3, 4]]);
