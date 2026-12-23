pragma circom 2.0.0;
function g(x) { return x * 2; }
function f(c) { while (c) return g(c); return 1; }
template M() { signal input a; signal output b; var v = f(a); b <-- v; }
component main = M();
