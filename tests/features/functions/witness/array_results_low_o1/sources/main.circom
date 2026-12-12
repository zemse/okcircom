pragma circom 2.2.3;
function same(x) { return x; }
function dbl(x) { var t[2] = x; return [t[0] * 2, t[1] * 2, t[0] + t[1]]; }
function g(x, a) { var t[2] = x; return t[0] + t[1] * 3 + a; }
function h(a) { log("h", a); return a > 1 ? 1 : 0; }
function declared(a) { var w[2][2] = [[a, a * 2], [a * 3, a * 4]]; var k = a > 1 ? 1 : 0; var y[2] = same(w[k]); return y[0] + y[1] * 5; }
function returned(a) { var w[2][2] = [[a, a * 2], [a * 3, a * 4]]; var k = a > 1 ? 1 : 0; return same(w[k]); }
function rows(a) { var w[2][2] = [[a, a * 2], [a * 3, a * 4]]; var k = a > 1 ? 1 : 0; var z[2][2]; z[1] = same(w[k]); z[0] = same(w[1 - k]); return z[0][1] * 7 + z[1][1] + z[1][0] * 3; }
function assigned(a) { var w[2][2] = [[a, a * 2], [a * 3, a * 4]]; var k = a > 1 ? 1 : 0; var y[2]; y = same(w[k]); return y[0] + y[1] * 5; }
function unknownRow(a) { var w[2][2] = [[a, a * 2], [a * 3, a * 4]]; var k = a > 1 ? 1 : 0; var z[2][2]; z[k] = same(w[k]); return z[0][1] * 7 + z[1][1] + z[1][0] * 3; }
function longer(a) { var w[2][2] = [[a, a * 2], [a * 3, a * 4]]; var k = a > 1 ? 1 : 0; var y[3] = dbl(w[k]); return y[0] + y[1] * 5 + y[2] * 11; }
function looped(a) { var w[2][2] = [[a, a * 2], [a * 3, a * 4]]; var r = 0; for (var i = 0; i < 2; i++) { var k = a > i ? 1 : 0; var y[2] = same(w[k]); r += y[1] * (i + 1) + y[0]; } return r; }
function switched(a) { var w[2][2] = [[a, a * 2], [a * 3, a * 4]]; var y[2] = same(a > 1 ? w[1] : w[0]); return y[0] + y[1] * 5; }
function branched(a) { var w[2][2] = [[a, a * 2], [a * 3, a * 4]]; var k = a > 1 ? 1 : 0; if (a > 3) { var y[2] = same(w[k]); return y[0] + y[1] * 5; } return 1; }
template M() {
  signal input a;
  signal output o[13];
  var w[2][2] = [[a, a * 2], [a * 3, a * 4]];
  o[0] <-- declared(a);
  var y[2] = returned(a);
  o[1] <-- y[0] + y[1] * 5;
  o[2] <-- rows(a);
  o[3] <-- assigned(a);
  o[4] <-- unknownRow(a);
  o[5] <-- longer(a);
  o[6] <-- looped(a);
  o[7] <-- switched(a);
  o[8] <-- branched(a);
  o[9] <-- g(w[(a * 12345) \ 7 % 2], a);
  o[10] <-- g(w[h(a)], a);
  o[11] <-- g((a * 3) % 2 == 1 ? w[1] : w[0], a);
  var v[2] = same(w[a > 2 ? 1 : 0]);
  o[12] <-- v[0] + v[1] * 9;
}
component main = M();
