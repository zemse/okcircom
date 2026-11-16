pragma circom 2.2.3;
template Unused$() { signal input x; x === y; }
template T() { signal input x; signal output y; y <== x; }
component main = T();
