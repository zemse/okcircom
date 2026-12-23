pragma circom 2.2.3;
function g(x) { return [x, x + 1]; }
template T() { signal input a; signal output o[2]; o[0] <== a; o[1] <== a + 1; g(a) === o; }
component main = T();
