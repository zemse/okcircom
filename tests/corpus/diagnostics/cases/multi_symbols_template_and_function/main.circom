pragma circom 2.2.3;
function f(n) {
    return qq;
}
template T() {
    signal input a;
    signal output o;
    var x = zz + f(1);
    o <== a;
}
component main = T();
