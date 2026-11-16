pragma circom 2.2.3;
template T() { signal input x; signal output y; y <== x; }
template T$main() { signal input x; signal output y; y <== x * x; }
component main = T$main();
