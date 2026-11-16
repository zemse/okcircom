pragma circom 2.1.0;
function g(x) { var a = 3; var b = 4; { var b = a; a = x; b = b + a; } if (x == 2) { b = 9; } return a * 100 + b; }
template T() { signal input a; signal output o; signal output p; signal output w; o <== a * g(2); p <== a * g(5); w <-- g(a); }
component main = T();
