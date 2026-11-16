pragma circom 2.1.0;
function g(x) { var z; var s = 0; { var z = x + 1; s = z * 2; } return s + z; }
template T() { signal input a; signal output o; signal output w; o <== a * g(6); w <-- g(a); }
component main = T();
