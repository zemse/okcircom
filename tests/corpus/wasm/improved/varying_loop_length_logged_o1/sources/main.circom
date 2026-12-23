pragma circom 2.2.3;
function f(x) { var s = 0; for (var i = 0; i < 3; i++) { var n = i + 1; var t[n]; t[0] = x; s += t[0]; } return s; }
template M() { signal input a; signal input u; signal output b; var v = f(2); b <== a * v; log(v); }
component main = M();
