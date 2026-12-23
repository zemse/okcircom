pragma circom 2.2.3;
function f(x, k) { var s = 0; for (var i = 0; i < k; i++) { var n = i + 1; var t[n]; t[i] = x * n; s += t[i]; } return s; }
template M() { signal input a; signal output b; signal output c; b <-- f(a, 3); c <-- f(a, 4); b === 6 * a; c === 10 * a; }
component main = M();
