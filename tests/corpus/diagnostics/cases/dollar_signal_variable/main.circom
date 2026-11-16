pragma circom 2.2.3;
template A$b() { signal input x; signal output y; var k = x; y <== k; }
component main = A$b();
