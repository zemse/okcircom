pragma circom 2.2.3;
function f(x) { _ = x; return x + 1; }
template Main() { signal input s; signal output o; o <-- f(s); o === s + 1; }
component main = Main();
