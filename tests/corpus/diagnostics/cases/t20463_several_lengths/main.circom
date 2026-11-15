pragma circom 2.2.3;
function f(n) {
    var x[n][2];
    var y[n][n];
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
