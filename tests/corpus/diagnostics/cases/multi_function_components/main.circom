pragma circom 2.2.3;
template U() {
    signal input x;
    signal output y;
    y <== x;
}
function f(n) {
    component c, d;
    return 1;
}
template T() {
    signal input a;
    signal output o;
    var y = f(1);
    o <== a;
}
component main = T();
