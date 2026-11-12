pragma circom 2.2.3;

// Inline-array arguments of the main component, one of them zero-padded.
template ArrayMainArgs(n, v, m) {
    signal input x[n];
    signal output y;
    signal output z[2];
    y <== x[0] * v[1][1] + x[n - 1] * m + v[1][0];
    z <== [x[0] * v[0][0], x[1] + v[0][1]];
}

component main {public [x]} = ArrayMainArgs(2, [[1, 2], [3]], 5);
