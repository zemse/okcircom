pragma circom 2.2.3;
function f(n) {
    var a[2] = [1, 2];
    var x[a[0]];
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
