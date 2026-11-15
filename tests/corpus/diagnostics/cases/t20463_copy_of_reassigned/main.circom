pragma circom 2.2.3;
function f(n) {
    var a = 2;
    var b = a;
    a = 3;
    var x[b];
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
