pragma circom 2.0.0;
// Known loops of function code constraint generation never runs (after a return under a condition unknown
// at compile time, or in a call in an inline switch arm with an unknown condition) longer than okcircom
// unrolls there: the witness runs them at run time.
function sum(x) { if (x > 1) { return 1; } var s = 0; for (var i = 0; i < 100000; i++) { s = s + i * x + 1; } return s; }
function find(x) { if (x > 1) { return 2; } var i = 0; while (1 == 1) { i++; if (i == 70000 + x) { return i; } } return 0; }
function cycle(x) { if (x > 1) { return 3; } var r[3] = [4, 5, 6]; var s = x; for (var i = 0; i < 90000; i++) { s = s + r[i % 3]; } return s; }
function count(y) { var s = 0; while (s < 200000) { s += y; } return s; }
template M() {
    signal input a;
    signal output b;
    signal output c;
    signal output d;
    signal output e;
    b <-- sum(a);
    c <-- find(a);
    d <-- cycle(a);
    e <-- a == 0 ? count(3) : a;
    b * a === 0;
}
component main = M();
