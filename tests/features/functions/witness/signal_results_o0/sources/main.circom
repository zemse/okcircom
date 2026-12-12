pragma circom 2.2.3;
function same(x) { return x; }
function id2(x) { return same(x); }
template C() { signal input i[1]; signal output q; q <== i[0] * 2; }
template D() { signal input i[2][1]; signal output q; q <== i[0][0] + i[1][0]; }
template S(n) { signal input i; signal output q[2]; q[0] <== i + n; q[1] <== i * 2; }
template M() {
  signal input a;
  var w[2][2] = [[a, a * 2], [a * 3, a * 4]];
  var w3[2][3] = [[a, a * 2, a + 7], [a * 3, a * 4, a + 9]];
  var w1[2][1] = [[a + 5], [a * 3 + 1]];
  var wd[2][2][2] = [[[a, a * 2], [a * 3, a * 4]], [[a + 1, a + 2], [a + 3, a + 4]]];
  var k = a > 1 ? 1 : 0;
  signal output whole[2];
  whole <-- same(w[k]);
  signal mid[2];
  mid <-- same(w[k]);
  signal output sum;
  sum <== mid[0] + mid[1];
  signal output longer[2];
  longer <-- same(w3[k]);
  signal output rows[2][2];
  rows[0] <-- same(w[k]);
  rows[1] <-- same(w[1 - k]);
  signal output grid[2][2];
  grid <-- same(wd[k]);
  signal output looped[2][2];
  for (var i = 0; i < 2; i++) { looped[i] <-- same(w[k]); }
  signal output cut[2][2];
  cut[1] <-- same(w3[k]);
  cut[0] <-- same(w3[1 - k]);
  signal output unknownRow[2][2];
  unknownRow[k] <-- same(w[k]);
  signal output unknownGrid[2][2][2];
  unknownGrid[k] <-- same(wd[k]);
  signal output mixed[2][2][2];
  mixed[1][k] <-- same(w[k]);
  signal output branched[2];
  if (a > 3) { branched <-- same(w[k]); } else { branched <-- same(w[0]); }
  signal output either[2];
  if (a > 1) { either <-- same(w[k]); } else { either[0] <-- 1; either[1] <-- 2; }
  signal output switched[2];
  switched <-- same(a > 1 ? w[0] : w[1]);
  signal output nested[2];
  nested <-- id2(w[k]);
  signal output twice[2];
  twice <-- same(same(w[k]));
  signal m[2][2];
  m[0][0] <== a; m[0][1] <== a * 2; m[1][0] <== a * 3; m[1][1] <== a + 4;
  signal output fromSignal[2];
  fromSignal <-- same(m[k]);
  component s[2];
  for (var j = 0; j < 2; j++) { s[j] = S(j); s[j].i <== a + j; }
  signal output fromComponent[2];
  fromComponent <-- same(s[k].q);
  component c = C();
  c.i <-- same(w1[k]);
  component d = D();
  d.i[0] <-- same(w1[k]);
  d.i[1] <-- same(w1[1 - k]);
  signal output inputs;
  inputs <== c.q + d.q;
}
component main = M();
