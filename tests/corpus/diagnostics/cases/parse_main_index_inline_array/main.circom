pragma circom 2.2.3;
template T(n, c) {
    signal input a[n];
    signal output o;
    var s = 0;
    for (var i = 0; i < n; i++) { s += c[i]; }
    o <== a[0] * s;
}
component main = T(2, [[1,2],[3,4]][1]);
