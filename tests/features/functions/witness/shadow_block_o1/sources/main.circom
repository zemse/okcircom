pragma circom 2.1.0;
function g(x) { var t = 1; { var t = x + 2; x = t; } return x * t; }
template T() { signal input a; signal output o; signal output w; o <== a * g(3); w <-- g(a); }
component main = T();
