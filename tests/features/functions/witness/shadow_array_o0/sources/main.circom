pragma circom 2.1.0;
function g(x) { var n = 2; var s = 0; { var n[2]; n[0] = x; n[1] = 4; s = n[0] + n[1]; } return s + n; }
template T() { signal input a; signal output o; signal output w; o <== a * g(5); w <-- g(a); }
component main = T();
