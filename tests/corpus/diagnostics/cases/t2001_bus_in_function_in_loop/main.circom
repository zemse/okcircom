pragma circom 2.2.3;
bus Pt() {
    signal x;
}
bus Q(n) {
    signal v[n];
}
function F(m) {
    for (var i = 0; i < m; i++) {
        Q(i) a[i];
    }
    return 1;
}
template T() {
    signal input x;
    var k = F(1);
}
component main = T();
