pragma circom 2.1.0;
template S(n){ signal input i; signal output q[n]; q[0] <== i * i; for (var k = 1; k < n; k++) q[k] <== q[k-1] + k; }
template M(){ signal input a; signal output o[12]; component c; component d; component e;
var v[3] = [7, 8, 9]; v = a > 1 ? (a > 4 ? c.q : [4, 5, 6]) : [1, 2, 3];
signal x[3]; x <-- a > 1 ? (a > 4 ? c.q : [4, 5, 6]) : [1, 2, 3];
var w[3] = [7, 8, 9]; w = a > 1 ? (a > 4 ? d.q : [4, 5, 6]) : [1, 2, 3];
var u[3] = [7, 8, 9]; u = a > 1 ? (a > 3 ? e.q : c.q) : [1, 2, 3];
for (var i = 0; i < 3; i++) { o[i] <-- v[(a + i) % 3]; o[3 + i] <-- x[(a + i) % 3]; o[6 + i] <-- w[(a + i) % 3]; o[9 + i] <-- u[(a + i) % 3]; }
c = S(2); c.i <== a; d = S(4); d.i <== a + 1; e = S(2); e.i <== a + 2; }
component main = M();
