pragma circom 2.1.0;
template S(n){ signal input i; signal output q[n]; q[0] <== i * i; for (var k = 1; k < n; k++) q[k] <== q[k-1] + k; }
function f(x) { return [x, x + 1, x + 2]; } function g(x) { return [x * 2, x * 3, x * 4]; }
template M(){ signal input a; signal output o[9]; component c;
var v[3] = [7, 8, 9]; v = 2 > 1 ? (a > 4 ? f(a) : g(a)) : [1, 2, 3];
var w[3] = [7, 8, 9]; w = 2 > 1 ? (a > 4 ? c.q : [4, 5, 6]) : [1, 2, 3];
signal x[3]; x <-- 0 > 1 ? [1, 2, 3] : (a > 4 ? c.q : [4, 5, 6]);
for (var i = 0; i < 3; i++) { o[i] <-- v[(a + i) % 3]; o[3 + i] <-- w[(a + i) % 3]; o[6 + i] <-- x[(a + i) % 3]; }
c = S(2); c.i <== a; }
component main = M();
