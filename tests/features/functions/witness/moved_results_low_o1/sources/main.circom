pragma circom 2.2.3;
function same(x) { return x; }
function lg(x, a) { log("lg", a); return x; }
function g(x, a) { var t[2] = x; return t[0] + t[1] * 3 + a; }
function inner(w, k, a) { return g(same(w[k]), a); }
function loops(w, k) { var s = 0; for (var i = 0; i < 3; i++) { s += g(same(w[k]), i); } return s; }
function deep(w, k) { var t = g(same(same(w[k])), 1); return t; }
template M() {
  signal input a;
  signal output o[16];
  var w[2][2] = [[a, a * 2], [a * 3, a * 4]];
  var k = a > 1 ? 1 : 0;
  o[0] <-- g(same(w[k]), a);
  var t = g(same(w[k]), a);
  o[1] <-- t + 1;
  o[2] <-- inner(w, k, a);
  o[3] <-- g(same(same(w[k])), a);
  var s = 0;
  for (var i = 0; i < 3; i++) { s += g(same(w[k]), i); }
  o[4] <-- s;
  var u = 5;
  if (a > 2) u = g(same(w[k]), a);
  o[5] <-- u;
  o[6] <-- g(same(w[k]), a) + g(same(w[1 - k]), 1);
  var v[2] = [g(same(w[k]), a), 7];
  o[7] <-- v[0] + v[1];
  var r = 0;
  for (var i = 0; i < 3; i++) r += g(same(w[k]), i);
  o[8] <-- r;
  o[9] <-- loops(w, k);
  var b = 1;
  if (a > 2) { b = g(same(w[k]), a); }
  o[10] <-- b;
  o[11] <-- g(same(same(w[1 - k])), g(same(w[k]), 2));
  o[12] <-- g(lg(w[k], a), a);
  o[13] <-- g(same(a > 1 ? w[0] : w[1]), a);
  o[14] <-- deep(w, k);
  signal x[2][2];
  x[0][0] <== a; x[0][1] <== a * 2; x[1][0] <== a * 3; x[1][1] <== a + 4;
  o[15] <-- g(same(x[k]), a);
}
component main = M();
