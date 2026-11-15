pragma circom 2.2.3;
template U() {
    signal input x;
    signal output y;
    y <== x;
}
function f(n) {
    if (n > 0) {
        return 1;
    }
}
template T() {
    signal input a;
    signal output o;
    component c = U();
    c.zz <== a;
    var y = f(1);
    o <== a;
}
component main = T();
