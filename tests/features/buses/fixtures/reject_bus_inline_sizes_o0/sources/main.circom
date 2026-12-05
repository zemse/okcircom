pragma circom 2.2.0;

bus P() { signal x; signal y; }
bus Q() { signal x; signal y; }

template Main() { input P() p[2]; input P() q[3]; output P() o[2][2]; o <== [p, q]; }

component main = Main();
