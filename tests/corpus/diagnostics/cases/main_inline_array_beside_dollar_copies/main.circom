pragma circom 2.2.3;
template X(n) { signal input x[2]; signal output y; y <== x[0] * n[1]; }
template X$main() { signal input x; signal output y; y <== x; }
template X$main$() { signal input x; signal output y; y <== x; }
component main = X([3,4]);
