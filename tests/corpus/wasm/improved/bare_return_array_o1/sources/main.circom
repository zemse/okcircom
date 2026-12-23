pragma circom 2.0.0;
function f(c) { if (c) return [3, 4]; return [1, 2]; }
template M() { signal input a; signal output b; var v[2] = f(a); b <-- a * v[0]; }
component main = M();
