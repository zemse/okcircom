pragma circom 2.2.3;
bus P() { signal x; signal y; }
template Main() { input P() p[0]; input P() q; signal input s; signal output o; o <== q.x * q.y + s; }
component main = Main();
