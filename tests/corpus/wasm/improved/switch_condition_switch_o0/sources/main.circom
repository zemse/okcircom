pragma circom 2.2.3;
template Main() { signal input s; signal output o; o <-- (s == 0 ? 3 : 4) == 3 ? 1 : 2; }
component main = Main();
