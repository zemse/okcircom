pragma circom 2.2.3;
function g(n) {
    var p[2];
    var y = p;
    return 1;
}
function f(n) {
    var p[2];
    var before = p;
    var z = g(n);
    var after = p;
    return 1;
}
template T() {
    signal input a;
    signal output o;
    var y = f(1);
    o <== a;
}
component main = T();
