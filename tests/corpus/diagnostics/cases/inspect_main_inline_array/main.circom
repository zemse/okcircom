pragma circom 2.0.0;
template U(m) {
    signal input x;
    signal output y;
    signal unused;
    y <== x * m[1][0];
}
template T(n, a) {
    signal input x;
    signal output y;
    signal unused;
    a[2] = 5;
    component u = U([[a[0], a[1]], [n, 4]]);
    u.x <== x;
    y <== u.y + a[2];
}
component main = T(7, [1, 2, 3]);
