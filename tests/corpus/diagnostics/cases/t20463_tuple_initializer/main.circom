pragma circom 2.2.3;
function f(n) {
    var (a, b) = (2, 3);
    var x[a];
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
