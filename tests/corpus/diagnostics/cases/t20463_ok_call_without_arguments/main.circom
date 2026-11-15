pragma circom 2.2.3;
function g() { return 2; }
function f(n) {
    var x[g()];
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
