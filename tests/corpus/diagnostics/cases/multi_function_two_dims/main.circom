pragma circom 2.2.3;
function f(n) {
    var p[2];
    var y = p;
    return 1;
}
template T() {
    signal input a;
    signal output o;
    var q[2];
    var y = f(1) + f(q);
    o <== a;
}
component main = T();
