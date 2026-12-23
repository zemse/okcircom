pragma circom 2.2.3;
function g(x) { return x + 1; }
function f(x) { var r = g(x) == 5 ? (x == 4 ? 10 : 20) : 30; return r; }
template Main() { signal input s; signal output o; o <-- f(s); o === 10; }
component main = Main();
