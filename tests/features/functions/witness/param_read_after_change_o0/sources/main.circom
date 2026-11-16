pragma circom 2.1.0;
function g(x) { var a = 4; var b = a * 2; x = x + b; var c = a + b; return x * c; }
template T() { signal input a; signal output o; signal output w; o <== a * g(3); w <-- g(a); }
component main = T();
