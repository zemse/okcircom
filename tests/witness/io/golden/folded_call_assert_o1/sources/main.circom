pragma circom 2.2.3;

// An `assert` over an unknown value keeps a call whose result is known: the reference runs it at run
// time, after the `log` of a call kept before it, and fails there.
function note(x) { log("note", x); return x; }
function check(x) { assert(x != 2); return 1; }

template FoldedCallAssert() {
    signal input i;
    signal output o[2];
    o[0] <-- note(5) + i;
    o[1] <-- check(i);
}

component main = FoldedCallAssert();
