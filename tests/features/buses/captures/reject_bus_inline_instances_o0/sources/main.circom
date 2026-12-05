pragma circom 2.2.0;

bus P(n) { signal x[n]; }

template Main() { input P(1) p; input P(2) q; output P(1) o[2]; o <== [p, q]; }

component main = Main();
