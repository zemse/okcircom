pragma circom 2.2.3;
function f(k) { var r; if (k > 5) r = 1; return r; }
template T() {
    signal input a;
    signal output c;
    signal output d;
    c <== a * f(7);
    d <-- a * f(2);
}
component main = T();
