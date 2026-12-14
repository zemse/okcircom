pragma circom 2.1.0;
template S(n){ signal input i; signal output q[n]; q[0] <== i * i + 30; for (var k = 1; k < n; k++) q[k] <== q[k-1] + k; }
template M(){ signal input a; signal output o[3]; signal output p[3]; signal output r[4]; component c; component d;
var v[3] = [7, 8, 9];
v = (a >> 0) & 1 == 1 ? ((a >> 1) & 1 == 1 ? c.q : ((a >> 2) & 1 == 1 ? [4, 5, 6] : c.q)) : [1, 2, 3];
signal w[3];
w <-- (a >> 0) & 1 == 1 ? ((a >> 1) & 1 == 1 ? ((a >> 2) & 1 == 1 ? ((a >> 3) & 1 == 1 ? d.q : [10, 11, 12]) : c.q) : [13, 14, 15]) : [16, 17, 18];
var u[4] = [20, 21, 22, 23];
u = (a >> 1) & 1 == 1 ? [24, 25, 26, 27] : ((a >> 0) & 1 == 1 ? ((a >> 2) & 1 == 1 ? c.q : d.q) : (a > 9 ? c.q : d.q));
o[0] <-- v[a % 3]; o[1] <-- v[(a + 1) % 3]; o[2] <-- v[(a + 2) % 3];
p <== w;
r[0] <-- u[a % 4]; r[1] <-- u[(a + 1) % 4]; r[2] <-- u[(a + 2) % 4]; r[3] <-- u[(a + 3) % 4];
c = S(2); c.i <== a; d = S(4); d.i <== a + 1; }
component main = M();
