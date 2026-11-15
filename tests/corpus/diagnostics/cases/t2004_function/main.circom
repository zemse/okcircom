pragma circom 2.2.3;
function f(n) {
    return f(n);
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(1);
}
component main = T();
