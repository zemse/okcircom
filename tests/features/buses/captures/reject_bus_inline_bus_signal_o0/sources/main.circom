pragma circom 2.2.0;

bus P() { signal x; signal y; }
bus Q() { signal x; signal y; }

template Main() { input P() p; signal input s; output P() o[2]; signal output t[2]; o <== [p, s]; t <== [s, p]; }

component main = Main();
