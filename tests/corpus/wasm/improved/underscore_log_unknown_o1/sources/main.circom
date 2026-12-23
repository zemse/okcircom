pragma circom 2.1.0;
function f(x){ var y; _ = y; log(x); return 5; }
template M(){ signal input a; signal output o; var v = f(a); o <== a * v; }
component main = M();
