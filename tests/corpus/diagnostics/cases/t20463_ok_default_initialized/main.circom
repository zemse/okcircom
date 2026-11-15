pragma circom 2.2.3;
function f(n) {
    var m;
    var x[m + 1];
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
