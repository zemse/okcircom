pragma circom 2.2.3;
template Main(k) { signal input s; signal output o; o <-- s * 2; o === (k == 1 ? s * 2 : s); }
component main = Main(1);
