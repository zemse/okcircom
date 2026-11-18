pragma circom 2.0.0;
template T() { signal input a; signal output c; signal output d; var y[3]; y[0] = 5; y[1] = 7; c <== a * y[0] + y[1]; d <-- a * y[2]; }
component main = T();
