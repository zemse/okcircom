pragma circom 2.2.3;
template Main() { signal input s; signal output o; o <== s; assert(s == 0 ? 0 : 1); }
component main = Main();
