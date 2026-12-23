pragma circom 2.2.3;
function f(x) { var s = 0; for (var i = 0; i < 2; i++) { var n = i + 2; var t[n]; if (x > 5) { t[0] = x; } else { t[n - 1] = 1; } s += t[0] + t[n - 1]; } return s; }
template M() { signal input a; signal output b; b <-- f(a); }
component main = M();
