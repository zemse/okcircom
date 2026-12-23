pragma circom 2.2.3;
template S(n) { signal input in; signal output q[n]; for (var i = 0; i < n; i++) q[i] <== in * (i + 1); }
template T() { signal input in[2]; signal output s; s <-- in[0] + in[1] * 3; }

template M() {
  signal input a;
  signal output o;
  component c[2];
  for (var j = 0; j < 2; j++) { c[j] = S(2); c[j].in <== a + j; }
  var k = a > 1 ? 1 : 0;
  var v[2][2] = [c[k].q, [1, 2]]; o <-- v[0][0] + v[0][1] * 3 + v[1][1];
}
component main = M();
