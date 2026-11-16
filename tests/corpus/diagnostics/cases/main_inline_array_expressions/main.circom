pragma circom 2.2.3;
template T(n, c) {
    signal input a[n];
    signal output o[n];
    for (var i = 0; i < n; i++) {
        o[i] <== a[i] * c[i];
    }
}
component main {public [a]} = T(3, [1 + 1, -2, 3 * 4]);
