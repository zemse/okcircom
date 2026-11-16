pragma circom 2.2.3;
template X(n) { signal input x[2]; signal output y; var a[2]; a[n[0]+5] = 1; y <== x[0]; }
template X$main() { signal input x; signal output y; y <== x; }
component main = X([1,2]);
