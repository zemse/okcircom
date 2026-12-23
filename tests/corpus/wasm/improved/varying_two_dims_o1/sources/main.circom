pragma circom 2.2.3;
function f(x) { var s = 0; for (var i = 1; i < 4; i++) { var n = i; var m = i + 1; var t[n][m]; for (var r = 0; r < n; r++) for (var c = 0; c < m; c++) t[r][c] = x * r + c; s += t[n - 1][m - 1]; } return s; }
template M() { signal input a; signal output b; b <-- f(a); b === 3 * a + 6; }
component main = M();
