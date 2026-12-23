pragma circom 2.2.3;
function f(x) { return x + 1; }
template T() { signal input a; signal output o; o <== a + 1; f(a) === f(a); o === f(a); }
component main = T();
