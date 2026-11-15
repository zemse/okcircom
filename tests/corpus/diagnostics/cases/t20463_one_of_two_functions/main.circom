pragma circom 2.2.3;
function g(n) {
    var m = 2;
    var x[m];
    return x[0];
}
function f(n) {
    var y[n * 2];
    return g(n);
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
