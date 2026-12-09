pragma circom 2.0.0;
// Functions constraint generation stops early: returns under conditions unknown at compile time, code
// after them only the witness runs, calls in inline switch arms never evaluated, and returns of different
// lengths copied into their destinations (only the returned cells read where a return is shorter: the
// reference's wasm copies the callee's memory past a shorter return, its C code only the returned cells).
function inv(x) { if (x == 0) { return 1; } return 1 / 0; }
function late(x) { if (x == 0) { return 1; } assert(x != 7); var z = 0; return 5 \ (z + 1); }
function pair(x) { if (x == 0) { return [3, 4]; } return [1, 2, 5]; }
function grid(x) { if (x == 0) { return [[1, 2], [3, 4]]; } return [[5, 6, 7], [8, 9, 1]]; }
function either(x) { if (x == 1) { return [7, 8]; } else { return [x, x + 1, x + 2]; } }
function outer(x) { if (x == 2) { return [9, 9, 9]; } return pair(x); }
function inner(x) { var v[3] = pair(x); return v[0] + v[1]; }
function guard(x) { assert(x < 3); return x; }
function count(x) { var i = 0; while (i < x) { i += 1; if (i == 4) { return i * 10; } } return i; }
template M() {
  signal input a;
  signal output b[12];
  b[0] <-- inv(a);
  b[1] <-- late(a);
  var v[3] = pair(a);
  b[2] <-- v[0] + v[1];
  var w[3];
  w[2] = 6;
  w = pair(a + 1);
  b[3] <-- w[0] + w[2];
  var g[2][3] = grid(a);
  b[4] <-- g[1][0] + g[1][2];
  var e[3] = either(a);
  b[5] <-- e[0] + e[1];
  var o[3] = outer(a);
  b[6] <-- o[0] + o[1];
  b[7] <-- inner(a);
  b[8] <-- a == 0 ? guard(1) : 2;
  b[9] <-- count(a);
  var u[2] = pair(a);
  b[10] <-- u[0] * u[1];
  signal c[2];
  c <-- pair(a);
  b[11] <== c[0] * c[1];
}
component main = M();
