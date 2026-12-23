pragma circom 2.2.3;
function row(x, k) { var r[3]; for (var j = 0; j < 3; j++) r[j] = x + k * j; return r; }
function sum(v) { return v[0] + v[1] + v[2]; }
function f(x) { var s = 0; for (var i = 0; i < 3; i++) { var n = i + 1; var t[n][3]; for (var r = 0; r < n; r++) t[r] = row(x, r); s += sum(t[n - 1]); } return s; }
template M() { signal input a; signal output b; b <-- f(a); b === 9 * a + 9; }
component main = M();
