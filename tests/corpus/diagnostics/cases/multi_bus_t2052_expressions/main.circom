pragma circom 2.2.0;
bus A() {
    signal s;
}
template U() {
    signal input i;
}
bus B(n) {
    signal a[U()];
    signal b[n.x];
    signal c[A()];
    signal d[f(n)];
    signal e[g(n)];
}
function f(x) { return x; }
template T() {
    signal input x;
}
component main = T();
