pragma circom 2.1.0;
template S(n){ signal input i; signal output q[n]; q[0] <== i * i + 30; for (var k = 1; k < n; k++) q[k] <== q[k-1] + k; }
template M(){ signal input a; signal output o[3]; signal output p[3]; component c; component d;
var v[2][3] = [[7, 8, 9], [1, 2, 3]];
for (var j = 0; j < 2; j++) {
  v[(a + j) % 2] = (a >> 0) & 1 == 1 ? ((a >> 1) & 1 == 1 ? ((a >> 2) & 1 == 1 ? c.q : [4, 5, j]) : d.q) : (2 > 1 ? [10, 11, 12 + j] : c.q);
}
signal w[2][3];
w[a % 2] <-- 2 > 1 ? ((a >> 1) & 1 == 1 ? d.q : (2 > 1 ? [16, 17, 18] : c.q)) : [19, 20, 21];
o[0] <-- v[0][a % 3]; o[1] <-- v[1][(a + 1) % 3]; o[2] <-- v[a % 2][2];
p[0] <-- w[0][a % 3]; p[1] <-- w[1][(a + 1) % 3]; p[2] <-- w[a % 2][2];
c = S(2); c.i <== a; d = S(4); d.i <== a + 1; }
component main = M();
