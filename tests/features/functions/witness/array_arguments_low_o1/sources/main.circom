pragma circom 2.2.3;
bus P() { signal x[2]; signal y; }
template S(n) { signal input in; signal output q[n]; signal output r; r <== in + 100; for (var i = 0; i < n; i++) q[i] <== in * (i + 1); }
template T() { signal input in; signal output q[2][2]; for (var i = 0; i < 2; i++) { q[0][i] <== in * (i + 1); q[1][i] <== in + i; } }
function g(x, a) { var t[2] = x; return t[0] + t[1] * 3 + a; }
function g3(x) { var t[3] = x; return t[0] + t[1] * 3 + t[2] * 5; }
function h(x) { var t[2][2] = x; return t[0][0] + t[0][1] * 3 + t[1][0] * 5 + t[1][1] * 7; }
function two(x, y) { var t[2] = x; var u[3] = y; return t[0] + t[1] * 3 + u[2] * 7 + u[1]; }
function rec(x, n) { var t[2] = x; if (n == 0) return t[0] + t[1]; return rec(x, n - 1) * 2 + t[1]; }
function outer(a) {
  var w[2][2] = [[a, a * 2], [a * 3, a * 4]];
  var k = a > 1 ? 1 : 0;
  return g(w[k], a);
}
function same(x) { return x; }
template M() {
  signal input a;
  signal output o[14];
  signal output r[2];
  var w[2][2] = [[a, a * 2], [a * 3, a * 4]];
  var v[3][2][2];
  for (var i = 0; i < 3; i++) for (var j = 0; j < 2; j++) for (var l = 0; l < 2; l++) v[i][j][l] = a * (i + 1) + j * 10 + l * 100;
  var u[2][3] = [[1, 2, 3], [a, a + 1, a + 2]];
  signal s[3][2];
  for (var i = 0; i < 3; i++) for (var j = 0; j < 2; j++) s[i][j] <== a * (i + j + 1);
  component c[3];
  for (var j = 0; j < 3; j++) { c[j] = S(j + 1); c[j].in <== a + j; }
  component e[2];
  for (var j = 0; j < 2; j++) { e[j] = S(2); e[j].in <== a + j * 5; }
  component d = T();
  d.in <== a;
  P() p[3];
  for (var i = 0; i < 3; i++) { p[i].x[0] <== a * (i + 1); p[i].x[1] <== a + i; p[i].y <== a; }
  var k = a > 1 ? 1 : 0;
  var m = a > 1 ? (a > 4 ? 2 : 1) : 0;
  var j = a > 4 ? 1 : 0;
  o[0] <-- g(w[k], a);
  o[1] <-- h(v[m]);
  o[2] <-- g(s[m], a);
  o[3] <-- g(c[m].q, a);
  o[4] <-- g3(c[m].q);
  o[5] <-- g(e[k].q, a);
  o[6] <-- g(d.q[k], a);
  o[7] <-- g(a > 1 ? w[1] : w[0], a);
  o[8] <-- g(a > 1 ? e[1].q : e[0].q, a);
  o[9] <-- g(p[m].x, a);
  o[10] <-- a > 3 ? g(w[k], a) : a + 7;
  o[11] <-- rec(w[k], 2);
  o[12] <-- outer(a);
  o[13] <-- two(w[k], u[j]);
  var acc = 0;
  for (var i = 0; i < 3; i++) {
    var n = a > i ? 1 : 0;
    acc += g(w[n], i);
  }
  var y[2] = same(w[k]);
  r[0] <-- y[0] + acc;
  r[1] <-- y[1];
}
component main = M();
