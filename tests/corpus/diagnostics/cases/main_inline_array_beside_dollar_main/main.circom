pragma circom 2.2.3;
template T(n) { signal input x[2]; signal output y; y <== x[0] * n[1]; }
template T$main() { signal input x; signal output y; y <== x; }
component main = T([1,2]);
