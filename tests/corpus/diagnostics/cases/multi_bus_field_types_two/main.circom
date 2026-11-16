pragma circom 2.2.0;
function g() { var r[2]; return r; }
bus B(n) {
    signal a[g()];
    signal b[g()];
    signal c;
}
template T() {
    signal input x;
    B(1) p;
}
component main = T();
