pragma circom 2.1.0;
function g(x) { var a = 2, b = a + 1; var s = 0; { var a = x; s = a + b; } return s * 10 + a; }
template T() { signal input a; signal output o; signal output w; o <== a * g(9); w <-- g(a); }
component main = T();
