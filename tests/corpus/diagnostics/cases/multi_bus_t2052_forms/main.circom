pragma circom 2.2.0;
bus A(n) {
    signal s[n];
}
template U() {
    signal input i;
}
function f(x) { return x; }
bus B(n) {
    var v[2];
    var w = 1, z;
    component k = U();
    component q[2];
    signal a <== 1;
    signal b[n.x];
    signal c[U()];
    signal d[f(n.y)][n.z.w];
    A(1) e;
    A(n) g[2];
    signal h[f(1) + 2];
    signal i;
    i <== 2;
    i[n.q] <-- 3;
    for (var j = 0; j < 2; j++) { }
    { signal t; log("x"); }
}
template T() {
    signal input x;
}
component main = T();
