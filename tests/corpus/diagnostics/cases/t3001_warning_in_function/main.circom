pragma circom 2.2.3;
function f() {
    var x[3] = [1, 2];
    return x[1];
}
template T() {
    signal input a;
    signal output o;
    o <== a * f();
}
component main = T();
