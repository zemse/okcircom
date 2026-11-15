pragma circom 2.2.3;
function f(n) {
    var a = 1;
    var b = 2;
    (a, b) = (3, 4);
    var x[a];
    return 1;
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(2);
}
component main = T();
