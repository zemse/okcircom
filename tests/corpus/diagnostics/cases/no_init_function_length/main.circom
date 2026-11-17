pragma circom 2.2.3;
function f(k) { var n; var a[n]; return k; }
template T() {
    signal input a;
    signal output c;
    c <== a * f(2);
}
component main = T();
