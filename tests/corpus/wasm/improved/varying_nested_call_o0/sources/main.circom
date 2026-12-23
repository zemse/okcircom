pragma circom 2.2.3;
function sq(v) { return v * v; }
function g(x) { var s = 0; for (var i = 0; i < 3; i++) { var n = i + 2; var t[n]; for (var j = 0; j < n; j++) t[j] = sq(x + j); s += t[n - 1] - t[0]; } return s; }
function h(y) { return g(y) + g(y + 1); }
template M() { signal input a; signal output b; b <-- h(a); b === 24 * a + 40; }
component main = M();
