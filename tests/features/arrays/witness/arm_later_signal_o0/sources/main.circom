pragma circom 2.1.0;
template S(n){ signal input i; signal output q[n]; q[0] <== i * i; for (var k = 1; k < n; k++) q[k] <== q[k-1] + k; }
template M(){ signal input a; signal output o; component c;
signal x[3]; x <-- a > 1 ? c.q : [1, 2, 3]; o <-- x[0] + x[1] * 3 + x[2] * 9;
c = S(2); c.i <== a; }
component main = M();
