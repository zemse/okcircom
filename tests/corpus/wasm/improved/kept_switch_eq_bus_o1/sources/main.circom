pragma circom 2.2.3;
bus P() { signal x; signal y; }
template Main(k) { input P() p; input P() q; output P() o; o <== p; o === (k == 0 ? p : q); }
component main = Main(0);
