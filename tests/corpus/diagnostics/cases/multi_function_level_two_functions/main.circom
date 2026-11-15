pragma circom 2.2.3;
function g(n) {
    signal s;
    return 1;
}
function f(n) {
    signal t;
    return 1;
}
template T() {
    signal input a;
    signal output o;
    var z = f(1) + g(1);
    o <== a;
}
component main = T();
