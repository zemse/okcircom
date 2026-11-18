pragma circom 2.0.0;
function f(n) { var r; var acc[4]; for (var i = 0; i < n; i++) { acc[i] = i * i; r = acc[i]; } return r; }
function g(x) { var t; var u[2]; u[0] = x; return u[0] + t + u[1]; }
template T() { signal input a; signal output c; signal output d; c <== a * f(3); d <-- g(a); }
component main = T();
