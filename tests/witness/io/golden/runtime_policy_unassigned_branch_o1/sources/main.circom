pragma circom 2.2.3;

// A `<--` under a run-time `if` that is not taken: the reference leaves the output zero.
template Branch() {
    signal input x;
    signal output o;
    if (x == 0) {
        o <-- 5;
    }
}

component main = Branch();
