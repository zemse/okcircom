pragma circom 2.1.0;
function g(x) { var k = 2; var s = 0; if (x == 4) { var k = x + 5; s = k * 10; } else { var k = x - 1; s = k; } return s + k; }
template T() { signal input a; signal output o; signal output p; signal output w; o <== a * g(4); p <== a * g(9); w <-- g(a); }
component main = T();
