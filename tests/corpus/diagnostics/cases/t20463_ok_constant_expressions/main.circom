pragma circom 2.2.3;
function f(n) {
    var x[3 * 2 + 1];
    var m = 5;
    var y[m * m];
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
