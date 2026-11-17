pragma circom 2.0.0;
template T() { signal input a; signal output c; var x; c <== a * x; }
component main = T();
