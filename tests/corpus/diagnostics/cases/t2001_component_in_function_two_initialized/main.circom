pragma circom 2.2.3;
bus Pt() {
    signal x;
}
bus Q(n) {
    signal v[n];
}
function F(m) {
    component c = T(), d = T();
    return 1;
}
template T() {
    signal input x;
    var k = F(1);
}
component main = T();
