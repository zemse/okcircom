pragma circom 2.2.3;
function f() {
    return [1, 2, 3];
}
template T() {
    signal input a;
    signal output o;
    var x[2] = f();
    o <== a * x[1];
}
component main = T();
