pragma circom 2.2.3;
function f(x) { return x + 1; }
template S() { signal input x; signal output y; y <== x + 1; y === f(x); }
template T() { signal input a; signal output o; component s = S(); s.x <== a; o <== s.y; }
component main = T();
