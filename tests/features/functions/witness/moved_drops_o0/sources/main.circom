pragma circom 2.2.3;
function same(x) { return x; }
function pick(w, k) { return w[k]; }
function z(x) { return x; }
function g(x, a) { var t[2] = x; return t[0] + t[1] * 3 + a; }
template S(n) {
  signal input a;
  signal output o;
  var w[2][2] = [[a, a * 2], [a * 3, a * 4]];
  var k = a > 1 ? 1 : 0;
  var s = 3;
  if (n) s = g(pick(w, k), a);
  o <-- s;
}
template M() {
  signal input a;
  signal output o[5];
  var w[2][2] = [[a, a * 2], [a * 3, a * 4]];
  var k = a > 1 ? 1 : 0;
  if (z(a) > 2) o[0] <-- g(pick(w, k), a) + 1; else o[0] <-- 1;
  if (z(a) > 3) o[1] <-- g(same(w[k]), a) + 1; else o[1] <-- 2;
  var s = a > 2 ? g(pick(w, k), a) : 7;
  o[2] <-- s;
  component c[2];
  for (var i = 0; i < 2; i++) { c[i] = S(i); c[i].a <== a; o[3 + i] <== c[i].o; }
}
component main = M();
