pragma circom 2.0.0;
function f(c) { var s = 7; if (c == 1) s = c == 2 ? 10 : 1; return s; }
template M() { signal input a; signal output b; b <-- f(a); b === 1; }
component main = M();
