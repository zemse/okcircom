pragma circom 2.2.3;
function f(x) { return x + 1; }
function h(x) { var t = x * 3; var u = t + 1; return u - 1; }
template T() { signal input a; signal output o; o <== a + 1; h(a) + 1 === o + 0; f(a) === o; }
component main = T();
