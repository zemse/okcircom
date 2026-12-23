pragma circom 2.2.3;
bus V(n) { signal v[n]; }
bus H(n) { V(n) h[1]; V(0) e[2]; signal k; }
template Main() { input H(0) a; input H(2) b; signal output o; o <== a.k + b.h[0].v[0] * b.h[0].v[1] + b.k; }
component main = Main();
