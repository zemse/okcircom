pragma circom 2.2.0;
bus P() { signal x; signal y; }
template M() { input P() p[0]; input P() q[0]; output P() o[2][0]; o <== [p, q]; }
component main = M();
