pragma circom 2.0.0;
template T() { signal input a; signal input b; signal output c; var x; var k; x = a + b; for (k = 0; k < 2; k++) { x = x * 2; } c <-- x * x; c === x * x; }
component main = T();
