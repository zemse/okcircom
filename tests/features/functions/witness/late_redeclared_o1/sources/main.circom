pragma circom 2.1.0;
function g(x) { var t = x; var r = 0; { var b = t; var t = 5; r = b; } return r * 100 + t; }
template T() { signal input a; signal output o; signal output w; o <== a * g(8); w <-- g(a); }
component main = T();
