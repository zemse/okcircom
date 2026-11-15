pragma circom 2.2.3;
function f(n) {
    if (n > 0) {
        return 1;
    }
}
template T() {
    signal input a;
    signal output o;
    o <== a * f(1);
}
component main = T();
