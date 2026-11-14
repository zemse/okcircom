pragma circom 2.2.3;

// `a` is assigned only under a run-time `if` that is not taken; the reference reads it as zero, and O1
// keeps it because a row uses it.
template Read() {
    signal input x;
    signal a;
    signal output o;
    if (x == 0) {
        a <-- 5;
    }
    o <-- a * x + 1;
    o === a * x + 1;
}

component main = Read();
