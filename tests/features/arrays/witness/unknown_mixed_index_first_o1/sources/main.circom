pragma circom 2.2.3;
template S(n) { signal input in; signal output q[n]; for (var i = 0; i < n; i++) q[i] <== in * (i + 1); }
template M() {
  signal input a;
  signal output o;
  signal x[2];
  component c[2];
  for (var j = 0; j < 2; j++) { c[j] = S(j + 1); c[j].in <== a + j; }
  var k = a > 1 ? 1 : 0;
  var v[2] = c[k].q;
  var u[3] = [5, 6, 7];
  u = c[k].q;
  var w[2][2];
  w[1] = c[k].q;
  var z[2] = [8, 9];
  z = a > 3 ? c[k].q : [10, 11];
  x <-- c[k].q;
  o <-- v[0] + v[1] * 3 + u[0] * 5 + u[1] * 7 + u[2] * 11 + w[1][0] * 13 + w[1][1] * 17 + z[0] * 19 + z[1] * 23 + x[0] * 29 + x[1] * 31 + v[k] * 37 + u[k + 1] * 41 + z[k] * 43;
}
component main = M();
