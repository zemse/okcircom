pragma circom 2.1.0;
function h(y) { var c = 10; { var c = y + 1; y = c * 2; } return y + c; }
function g(x) { var b = h(1); var s = 0; { var b = h(x); s = b; } return s * 1000 + b; }
template T() { signal input a; signal output o; signal output w; o <== a * g(3); w <-- g(a); }
component main = T();
