pragma circom 2.2.3;
template Main() { signal input s; signal output o; o <== s; log(s == 0 ? 1 : 2); }
component main = Main();
