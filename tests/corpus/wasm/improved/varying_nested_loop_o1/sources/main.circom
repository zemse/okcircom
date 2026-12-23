pragma circom 2.2.3;
function g(x) { var s = 0; for (var i = 0; i < 2; i++) { var n = i + 1; var t[n]; t[n - 1] = x * n; s += t[n - 1]; } return s; }
function f(x) { var s = 0; for (var i = 0; i < 3; i++) { var m = i + 1; var u[m][2]; u[m - 1][1] = g(x + i); s += u[m - 1][1]; } return s; }
template M() { signal input a; signal output b; b <-- f(a); b === 9 * a + 9; }
component main = M();
