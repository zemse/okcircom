pragma circom 2.2.3;
function pick(w, k) { return w[k]; }
function sw(w, c) { return c > 1 ? w[1] : w[0]; }
function pickd(w, k) { if (k > 0) { return w[k]; } return w[0]; }
function wrap(w, k) { return pick(w, k); }
function one(w, k) { return w[k]; }
function g(x, a) { var t[2] = x; return t[0] + t[1] * 3 + a; }
function body(w, k) { var y[2] = pick(w, k); var z[2][2]; z[1] = pick(w, 1 - k); z[k] = pick(w, k); return y[0] + y[1] * 3 + z[1][1] * 5 + z[0][0] + g(pick(w, k), 2); }
template M() {
  signal input a;
  var w[2][2] = [[a, a * 2], [a * 3, a * 4]];
  var w1[2][1] = [[a + 5], [a * 3 + 1]];
  var k = a > 1 ? 1 : 0;
  signal output whole[2];
  whole <-- pick(w, k);
  signal output rows[2][2];
  rows[0] <-- pick(w, k);
  rows[1] <-- pick(w, 1 - k);
  signal output unknownRow[2][2];
  unknownRow[k] <-- pick(w, k);
  signal output narrow[2][2];
  narrow[1] <-- one(w1, k);
  narrow[0] <-- one(w1, 1 - k);
  var y[2] = pick(w, k);
  signal output declared;
  declared <-- y[0] + y[1] * 5;
  signal output moved;
  moved <-- g(pick(w, k), a);
  signal output switched[2];
  switched <-- sw(w, a);
  signal output movedSwitch;
  movedSwitch <-- g(sw(w, a), 1);
  signal output branched[2];
  branched <-- pickd(w, k);
  signal output wrapped[2];
  wrapped <-- wrap(w, k);
  signal output movedWrap;
  movedWrap <-- g(wrap(w, k), 1);
  signal output inBody;
  inBody <-- body(w, k);
  var s = 0;
  for (var i = 0; i < 2; i++) { s += g(pick(w, k), i); }
  signal output looped;
  looped <-- s;
}
component main = M();
