pragma circom 2.2.3;
function f(n) {
    var x[2];
    return x[n];
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(3);
}
component main = T();
