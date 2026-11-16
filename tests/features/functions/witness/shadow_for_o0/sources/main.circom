pragma circom 2.1.0;
function g(x) { var k = 3; var s = 0; for (var i = 0; i < 3; i++) { var k = i * x; s += k; } return s + k; }
template T() { signal input a; signal output o; signal output w; o <== a * g(2); w <-- g(a); }
component main = T();
