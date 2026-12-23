pragma circom 2.1.0;
function g(x){ var y; _ = y; return 4; }
function f(x){ log(x); return g(x) + 1; }
template M(){ signal input a; signal output o; var v = f(a); o <== a * v; }
component main = M();
