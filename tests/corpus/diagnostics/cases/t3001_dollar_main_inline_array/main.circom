pragma circom 2.2.3;
template X$main(n) { signal input x[2]; signal output y; var a[2]; a[n[0]+5] = 1; y <== x[0]; }
component main = X$main([1,2]);
