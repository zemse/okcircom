pragma circom 2.1.0;
function g(x) { var n = 3; var i = 0; var s = 0; while (i < n) { var n = i + x; s += n; i++; } return s * 100 + n; }
template T() { signal input a; signal output o; signal output w; o <== a * g(10); w <-- g(a); }
component main = T();
