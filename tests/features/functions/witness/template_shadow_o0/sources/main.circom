pragma circom 2.1.0;
template T() { signal input a; signal output o; var t = 1; var c = 0; { var t = 5; c = t; } o <== a * (c * 10 + t); }
component main = T();
