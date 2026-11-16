pragma circom 2.2.3;
function f$(a) { return a + 1; }
template T$main() { signal input x; signal output y; y <== x * f$(2); }
component main = T$main();
