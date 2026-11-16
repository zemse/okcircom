pragma circom 2.2.3;
template A$b() { signal input x; signal output y; y <== x; }
template A() { signal input x; signal output y; y <== x; }
template A() { signal input x; signal output y; y <== x; }
component main = A$b();
