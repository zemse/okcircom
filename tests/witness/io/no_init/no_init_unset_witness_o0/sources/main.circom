pragma circom 2.0.0;
template T() { signal input a; signal output c; signal output d; var x; var y = 4; c <-- a * x + y; d <== a * y; }
component main = T();
