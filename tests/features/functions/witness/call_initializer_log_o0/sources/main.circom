pragma circom 2.1.0;
function h(n) { log(n); return n * 2; }
function g(x) { var a = h(3); var s = x * a; s = s + a; return s; }
template T() { signal input a; signal output w; w <-- g(a); w === a * 6 + 6; }
component main = T();
