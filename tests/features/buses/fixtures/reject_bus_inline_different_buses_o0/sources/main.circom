pragma circom 2.2.0;

bus P() { signal x; signal y; }
bus Q() { signal x; signal y; }

template Main() { input P() p; input Q() q; input P() r[2]; output P() o[2]; output P() n[2]; o <== [p, q]; n <== [p, r]; }

component main = Main();
