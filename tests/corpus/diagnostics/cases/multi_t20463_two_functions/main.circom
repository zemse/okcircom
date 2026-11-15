pragma circom 2.2.3;
function g(n) {
    var y[n];
    return 1;
}
function f(n) {
    var x[n];
    return 1;
}
template T() {
    signal input a;
    signal output o;
    var z = f(1) + g(1);
    o <== a;
}
component main = T();
