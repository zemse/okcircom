pragma circom 2.2.3;
function f(x) { for (var i = 0; i < 3; i++) { var n = i + 1; var t[n]; for (var j = 0; j < n; j++) t[j] = x * j + i; if (i == 2) return t; } return [0, 0, 0]; }
template M() { signal input a; signal output o[3]; o <-- f(a); o[2] === 2 * a + 2; }
component main = M();
