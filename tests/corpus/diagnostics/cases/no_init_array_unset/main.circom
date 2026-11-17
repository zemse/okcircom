pragma circom 2.0.0;
template T() { signal input a; signal output c; var y[2]; y[0] = 5; c <== a * y[1]; }
component main = T();
