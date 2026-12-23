pragma circom 2.2.3;
function f(x, k) { var s = 0; for (var i = 0; i < k; i++) { var n = i + 1; var t[n]; t[i] = x * n; s += t[i]; } return s; }
template M() { signal input a; signal output b[2]; for (var k = 0; k < 2; k++) b[k] <-- f(a, k + 2); }
component main = M();
