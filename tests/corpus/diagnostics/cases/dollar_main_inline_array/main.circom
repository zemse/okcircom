pragma circom 2.2.3;
template T$(n) { signal input a[2]; signal output b; signal unused; b <== a[0] * n[1]; }
component main = T$([2, 3]);
