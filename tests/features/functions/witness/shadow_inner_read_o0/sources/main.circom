pragma circom 2.1.0;
function g(x) { var t = 7; var r = 0; { var t = x * 3; r = t + 1; } return r + t; }
template T() { signal input a; signal output o; signal output w; o <== a * g(5); w <-- g(a); }
component main = T();
