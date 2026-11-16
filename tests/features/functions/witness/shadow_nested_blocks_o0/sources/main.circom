pragma circom 2.1.0;
function g(x) { var t = 2; var s = 0; { var t = 3; { var t = x; s = t; } s = s * 10 + t; } return s * 10 + t; }
template T() { signal input a; signal output o; signal output w; o <== a * g(7); w <-- g(a); }
component main = T();
