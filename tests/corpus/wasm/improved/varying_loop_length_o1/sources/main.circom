pragma circom 2.2.3;
function f(x) { var s = 0; for (var i = 0; i < 3; i++) { var n = i + 1; var t[n]; for (var j = 0; j < n; j++) t[j] = x + j; s += t[n - 1] * n; } return s; }
template M() { signal input a; signal output b; b <-- f(a); b === 6 * a + 8; }
component main = M();
