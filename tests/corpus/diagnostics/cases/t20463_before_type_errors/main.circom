pragma circom 2.2.3;
function f(n) {
    var x[n];
    var y[2];
    var z = y + 1;
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
