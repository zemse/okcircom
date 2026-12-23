pragma circom 2.2.3;
function g(x) { return x * 2; }
template Main() { signal input s; signal output o; o <-- g(s) == 0 ? 1 : 2; o * (o - 1) === 0; }
component main = Main();
